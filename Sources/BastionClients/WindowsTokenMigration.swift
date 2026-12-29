import BastionCore
import CryptoKit
import Foundation
import Network

enum TokenMigrationError: String, Error {
    case transport = "TRANSPORT_FAILED", missingProfile = "MISSING_MAC_PROFILE"
    case accountMismatch = "ACCOUNT_MISMATCH", invalidToken = "INVALID_TOKEN_PROOF"
}

public enum WindowsTokenMigration {
    public static func run(invitationFile: URL, enableAutomaticLogin: Bool) async throws {
        guard let profile = try PortalCredentialStore.load() else { throw TokenMigrationError.missingProfile }
        let channel = try TokenMigrationChannel()
        defer { channel.stop(); try? FileManager.default.removeItem(at: invitationFile) }
        var plaintext = try await channel.receive { invitation in
            try JSONEncoder().encode(invitation).write(to: invitationFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: invitationFile.path)
            FileHandle.standardOutput.write(Data("{\"ready\":true}\n".utf8))
        }
        defer { plaintext.resetBytes(in: 0..<plaintext.count) }
        do {
            let imported = try validatedProfile(payload: plaintext, current: profile)
            try PortalCredentialStore.save(imported)
            for domain in ["io.github.jiulifirm.bastion", "io.github.jiulifirm.bastion.login-preview"] {
                UserDefaults(suiteName: domain)?.set(enableAutomaticLogin, forKey: "PortalAutomaticLogin")
            }
            await channel.acknowledge(true)
        } catch {
            await channel.acknowledge(false)
            throw error
        }
    }

    static func validatedProfile(payload: Data, current: PortalLoginProfile) throws -> PortalLoginProfile {
        struct Payload: Decodable {
            let username: String
            let secret: String
            let algorithm: String
            let digits: Int
            let period: Int
            let proofTime: Int64
            let proofCode: String
        }
        guard payload.count <= 16_384, let value = try? JSONDecoder().decode(Payload.self, from: payload),
              value.secret.utf8.count <= 256, ["SHA1", "SHA256", "SHA512"].contains(value.algorithm),
              abs(Date().timeIntervalSince1970 - Double(value.proofTime)) <= 180 else { throw TokenMigrationError.invalidToken }
        guard value.username.caseInsensitiveCompare(current.username) == .orderedSame else { throw TokenMigrationError.accountMismatch }
        var uri = URLComponents()
        uri.scheme = "otpauth"; uri.host = "totp"; uri.path = "/Bastion"
        uri.queryItems = [URLQueryItem(name: "secret", value: value.secret),
                         URLQueryItem(name: "algorithm", value: value.algorithm),
                         URLQueryItem(name: "digits", value: String(value.digits)),
                         URLQueryItem(name: "period", value: String(value.period))]
        guard let text = uri.string else { throw TokenMigrationError.invalidToken }
        let token = try TOTP(text)
        guard try token.code(at: Date(timeIntervalSince1970: Double(value.proofTime))) == value.proofCode else {
            throw TokenMigrationError.invalidToken
        }
        return try PortalLoginProfile(username: current.username, password: current.password, otpInput: text, phoneToken: true)
    }

    public static func failureCode(_ error: any Error) -> String {
        if let error = error as? TokenMigrationError { return error.rawValue }
        if case PortalLoginError.keychain(let code) = error { return "KEYCHAIN_\(code)" }
        return "IMPORT_FAILED"
    }
}

final class TokenMigrationChannel: @unchecked Sendable {
    struct Invitation: Codable, Sendable {
        let id: String
        let host: String
        let port: UInt16
        let publicKey: String
    }
    private let id = UUID().uuidString
    private let key = P256.KeyAgreement.PrivateKey()
    private let host: String
    private let allowedPeer: String
    private let listener: NWListener
    private let queue = DispatchQueue(label: "bastion.token-migration")
    private var connection: NWConnection?
    private var pending: CheckedContinuation<Data, any Error>?
    private var buffer = Data()
    private var symmetric: SymmetricKey?
    private var stage = 0
    private var stopped = false
    private var published = false
    private var context: Data { Data(("bastion-token-migration-v1:" + id).utf8) }

    init(host: String = "192.0.2.50", allowedPeer: String = "192.0.2.51") throws {
        self.host = host
        self.allowedPeer = allowedPeer
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .init(host), port: .any)
        listener = try NWListener(using: parameters)
    }

    func receive(publish: @escaping @Sendable (Invitation) throws -> Void) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard pending == nil, !stopped else { continuation.resume(throwing: TokenMigrationError.transport); return }
                    pending = continuation
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        if case .ready = state, !self.published, let port = self.listener.port {
                            self.published = true
                            do { try publish(Invitation(id: self.id, host: self.host, port: port.rawValue,
                                publicKey: self.key.publicKey.x963Representation.base64EncodedString())) }
                            catch { self.finish() }
                        } else if case .failed = state { self.finish() }
                    }
                    listener.newConnectionHandler = { [weak self] candidate in
                        guard let self, self.connection == nil,
                              case .hostPort(let peer, _) = candidate.endpoint, peer == NWEndpoint.Host(self.allowedPeer) else {
                            candidate.cancel(); return
                        }
                        self.connection = candidate
                        self.listener.cancel()
                        candidate.start(queue: self.queue)
                        self.read()
                    }
                    listener.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + 120) { [weak self] in self?.finish() }
                }
            }
        } onCancel: { self.stop() }
    }

    private func read() {
        guard !stopped, stage < 2, let connection else { return }
        if buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length > 0, length <= 16_384 else { finish(); return }
            if buffer.count >= Int(length) + 4 {
                let frame = Data(buffer[4..<Int(length) + 4])
                buffer = Data(buffer.dropFirst(Int(length) + 4))
                handle(frame)
                return
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_388) { [weak self] data, _, complete, error in
            guard let self, !self.stopped else { return }
            if let data { self.buffer.append(data) }
            guard self.buffer.count <= 32_776, error == nil, !(complete && (data?.isEmpty ?? true)) else { self.finish(); return }
            self.read()
        }
    }

    private func handle(_ frame: Data) {
        do {
            if stage == 0 {
                struct Hello: Decodable { let id: String; let publicKey: String }
                let hello = try JSONDecoder().decode(Hello.self, from: frame)
                guard hello.id == id, let bytes = Data(base64Encoded: hello.publicKey), bytes.count == 65 else {
                    throw TokenMigrationError.transport
                }
                let peer = try P256.KeyAgreement.PublicKey(x963Representation: bytes)
                let shared = try key.sharedSecretFromKeyAgreement(with: peer)
                let material = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(repeating: 0, count: 32),
                    sharedInfo: context, outputByteCount: 64)
                let aes = material.withUnsafeBytes { SymmetricKey(data: $0.prefix(32)) }
                let proofKey = material.withUnsafeBytes { SymmetricKey(data: $0.suffix(32)) }
                symmetric = aes
                let proof = Data(HMAC<SHA256>.authenticationCode(for: Data("server-proof|".utf8) + context, using: proofKey))
                stage = 1
                connection?.send(content: proof, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.finish() } else { self?.read() }
                })
            } else {
                guard let symmetric else { throw TokenMigrationError.transport }
                let box = try AES.GCM.SealedBox(combined: frame)
                let plaintext = try AES.GCM.open(box, using: symmetric, authenticating: context)
                guard plaintext.count <= 16_384 else { throw TokenMigrationError.transport }
                stage = 2
                let continuation = pending
                pending = nil
                continuation?.resume(returning: plaintext)
            }
        } catch { finish() }
    }

    func acknowledge(_ success: Bool) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !stopped, let connection else { continuation.resume(); return }
                connection.send(content: Data([success ? 1 : 0]), completion: .contentProcessed { [weak self] _ in
                    self?.finish()
                    continuation.resume()
                })
            }
        }
    }
    func stop() { queue.async { [self] in finish() } }
    private func finish() {
        guard !stopped else { return }
        stopped = true
        listener.cancel(); connection?.cancel()
        symmetric = nil
        buffer.resetBytes(in: 0..<buffer.count)
        let continuation = pending
        pending = nil
        continuation?.resume(throwing: TokenMigrationError.transport)
    }
}
