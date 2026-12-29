import BastionCore
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import BastionClients

@Test("Windows .NET P256, HKDF, HMAC and AES-GCM public fixture opens in CryptoKit")
func windowsMigrationFixture() throws {
    struct Fixture: Decodable { let context, payload, publicKey, envelope, serverProof: String }
    let url = try #require(Bundle.module.url(forResource: "migration-public", withExtension: "json"))
    let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    var scalar = Data(repeating: 0, count: 32); scalar[31] = 1
    let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: scalar)
    let peer = try P256.KeyAgreement.PublicKey(x963Representation: #require(Data(base64Encoded: fixture.publicKey)))
    let context = Data(fixture.context.utf8)
    let material = try key.sharedSecretFromKeyAgreement(with: peer).hkdfDerivedSymmetricKey(
        using: SHA256.self, salt: Data(repeating: 0, count: 32), sharedInfo: context, outputByteCount: 64)
    let aes = material.withUnsafeBytes { SymmetricKey(data: $0.prefix(32)) }
    let proofKey = material.withUnsafeBytes { SymmetricKey(data: $0.suffix(32)) }
    let proof = try #require(Data(base64Encoded: fixture.serverProof))
    #expect(HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data("server-proof|".utf8) + context, using: proofKey))
    let box = try AES.GCM.SealedBox(combined: #require(Data(base64Encoded: fixture.envelope)))
    #expect(try AES.GCM.open(box, using: aes, authenticating: context) == Data(fixture.payload.utf8))
    #expect(throws: (any Error).self) { try AES.GCM.open(box, using: aes, authenticating: Data("WRONG-CONTEXT".utf8)) }
}

@Test("Migration accepts only the matching account and a fresh independently computed token proof")
func migrationValidation() throws {
    let current = try PortalLoginProfile(username: "OFFLINE-USER", password: "NONLIVE-PASSWORD", otpInput: nil, phoneToken: false)
    let seed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
    let timestamp = Int64(Date().timeIntervalSince1970)
    let code = try TOTP(seed).code(at: Date(timeIntervalSince1970: Double(timestamp)))
    func payload(username: String = "offline-user", proof: String = code, time: Int64 = timestamp) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["username": username, "secret": seed, "algorithm": "SHA1",
            "digits": 6, "period": 30, "proofTime": time, "proofCode": proof])
    }
    let imported = try WindowsTokenMigration.validatedProfile(payload: payload(), current: current)
    #expect(imported.phoneToken)
    #expect(imported.username == current.username)
    #expect(imported.password == current.password)
    #expect(try TOTP(#require(imported.otpInput)).code(at: Date(timeIntervalSince1970: Double(timestamp))) == code)
    #expect(throws: TokenMigrationError.accountMismatch) {
        try WindowsTokenMigration.validatedProfile(payload: payload(username: "OTHER-ACCOUNT"), current: current)
    }
    #expect(throws: TokenMigrationError.invalidToken) {
        try WindowsTokenMigration.validatedProfile(payload: payload(proof: "INVALID"), current: current)
    }
    #expect(throws: TokenMigrationError.invalidToken) {
        try WindowsTokenMigration.validatedProfile(payload: payload(time: timestamp - 600), current: current)
    }
}

@Test("Migration TCP handshake authenticates the receiver before accepting a single encrypted payload")
func migrationTransport() async throws {
    let channel = try TokenMigrationChannel(host: "127.0.0.1", allowedPeer: "127.0.0.1")
    defer { channel.stop() }
    let (stream, publisher) = AsyncStream<TokenMigrationChannel.Invitation>.makeStream()
    let receiving = Task { try await channel.receive { publisher.yield($0); publisher.finish() } }
    var iterator = stream.makeAsyncIterator()
    let invitation = try #require(await iterator.next())
    let expected = Data("OFFLINE-NONLIVE-TOKEN-PAYLOAD".utf8)
    let client = Task.detached { try migrationClient(invitation, payload: expected) }
    #expect(try await receiving.value == expected)
    await channel.acknowledge(true)
    #expect(try await client.value == 1)
}

@Test("Migration promptly rejects an EOF in the middle of a frame")
func migrationTruncatedFrame() async throws {
    let channel = try TokenMigrationChannel(host: "127.0.0.1", allowedPeer: "127.0.0.1")
    defer { channel.stop() }
    let (stream, publisher) = AsyncStream<TokenMigrationChannel.Invitation>.makeStream()
    let receiving = Task { try await channel.receive { publisher.yield($0); publisher.finish() } }
    var iterator = stream.makeAsyncIterator()
    let invitation = try #require(await iterator.next())
    _ = try await Task.detached { try migrationClient(invitation, payload: Data(), truncateHello: true) }.value
    let rejected = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            do { _ = try await receiving.value; return false } catch { return true }
        }
        group.addTask { try? await Task.sleep(for: .seconds(1)); return false }
        let first = await group.next() ?? false
        channel.stop()
        group.cancelAll()
        return first
    }
    #expect(rejected)
}

private func migrationClient(_ invitation: TokenMigrationChannel.Invitation, payload: Data, truncateHello: Bool = false) throws -> UInt8 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TokenMigrationError.transport }
    defer { Darwin.close(fd) }
    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = invitation.port.bigEndian
    address.sin_addr.s_addr = inet_addr(invitation.host)
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else { throw TokenMigrationError.transport }
    func send(_ bytes: Data) throws {
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                guard count > 0 else { throw TokenMigrationError.transport }
                offset += count
            }
        }
    }
    func receive(_ length: Int) throws -> Data {
        var result = Data(count: length)
        try result.withUnsafeMutableBytes { raw in
            var offset = 0
            while offset < length {
                let count = Darwin.recv(fd, raw.baseAddress!.advanced(by: offset), length - offset, 0)
                guard count > 0 else { throw TokenMigrationError.transport }
                offset += count
            }
        }
        return result
    }
    func frame(_ bytes: Data) throws {
        var length = UInt32(bytes.count).bigEndian
        try send(withUnsafeBytes(of: &length) { Data($0) } + bytes)
    }
    if truncateHello { try send(Data([0, 0])); return 0 }
    let privateKey = P256.KeyAgreement.PrivateKey()
    let peer = try P256.KeyAgreement.PublicKey(x963Representation: #require(Data(base64Encoded: invitation.publicKey)))
    let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
    let context = Data(("bastion-token-migration-v1:" + invitation.id).utf8)
    let material = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(repeating: 0, count: 32), sharedInfo: context, outputByteCount: 64)
    let aes = material.withUnsafeBytes { SymmetricKey(data: $0.prefix(32)) }
    let proofKey = material.withUnsafeBytes { SymmetricKey(data: $0.suffix(32)) }
    try frame(JSONSerialization.data(withJSONObject: ["id": invitation.id,
        "publicKey": privateKey.publicKey.x963Representation.base64EncodedString()]))
    let proof = try receive(32)
    #expect(HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data("server-proof|".utf8) + context, using: proofKey))
    let encrypted = try AES.GCM.seal(payload, using: aes, authenticating: context)
    try frame(#require(encrypted.combined))
    return try #require(receive(1).first)
}
