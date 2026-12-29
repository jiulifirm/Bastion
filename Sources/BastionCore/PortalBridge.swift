import CryptoKit
import Foundation
import Network

/// Loopback-only ingress for browsers without an OS external-protocol handler.
/// The browser pins this process's public key before sending any envelope.
public final class PortalBridge: @unchecked Sendable {
    public struct Configuration: Codable, Sendable {
        public let port: UInt16
        public let publicKey: String
    }
    static let origin = "https://bastion.example.com"
    static let context = Data("bastion-loopback-v1".utf8)
    private let key = P256.KeyAgreement.PrivateKey()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "bastion.portal-bridge")
    private let handler: @Sendable (String) -> Void
    private let deliveryHandler: @Sendable (PortalDelivery) -> Void
    private var continuation: CheckedContinuation<Configuration, any Error>?
    private var peers: [UUID: PortalBridgePeer] = [:]
    private var stopped = false
    private var started = false
    private var requests: [TimeInterval] = []

    public init(deliveryHandler: @escaping @Sendable (PortalDelivery) -> Void = { _ in },
                handler: @escaping @Sendable (String) -> Void) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.handler = handler
        self.deliveryHandler = deliveryHandler
    }

    public func start() async throws -> Configuration {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending in
                queue.async { [self] in
                    guard !started, !stopped else { pending.resume(throwing: BastionError.listenerFailed); return }
                    started = true
                    continuation = pending
                    listener.stateUpdateHandler = { [weak self] state in self?.changed(state) }
                    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                    listener.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self, self.continuation != nil else { return }
                        self.finish()
                    }
                }
            }
        } onCancel: { self.stop() }
    }

    private func changed(_ state: NWListener.State) {
        if case .ready = state, let port = listener.port {
            let pending = continuation
            continuation = nil
            pending?.resume(returning: Configuration(port: port.rawValue,
                publicKey: key.publicKey.x963Representation.base64EncodedString()))
        } else if case .failed = state { finish() }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, peers.count < 8, let port = listener.port else { connection.cancel(); return }
        let id = UUID()
        let peer = PortalBridgePeer(connection: connection, port: port.rawValue, queue: queue,
            receive: { [weak self] data in self?.consume(data) ?? false },
            close: { [weak self] in self?.peers.removeValue(forKey: id) })
        peers[id] = peer
        peer.start()
    }

    private func consume(_ data: Data) -> Bool {
        let now = Date().timeIntervalSince1970
        requests.removeAll { $0 < now - 60 }
        guard requests.count < 64 else { return false }
        requests.append(now)
        struct Envelope: Decodable { let publicKey: String; let sealedBox: String }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.publicKey.utf8.count <= 96, envelope.sealedBox.utf8.count <= 90_000,
              let publicBytes = Data(base64Encoded: envelope.publicKey),
              let sealed = Data(base64Encoded: envelope.sealedBox) else { return false }
        do {
            let publicKey = try P256.KeyAgreement.PublicKey(x963Representation: publicBytes)
            let shared = try key.sharedSecretFromKeyAgreement(with: publicKey)
            let symmetric = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(repeating: 0, count: 32),
                sharedInfo: Self.context, outputByteCount: 32)
            let box = try AES.GCM.SealedBox(combined: sealed)
            var plaintext = try AES.GCM.open(box, using: symmetric, authenticating: Self.context)
            defer { plaintext.resetBytes(in: 0..<plaintext.count) }
            guard plaintext.count <= 65_536, let value = String(data: plaintext, encoding: .utf8) else { return false }
            if value.hasPrefix("ssosecdb://") { handler(value) }
            else {
                guard let delivery = try? JSONDecoder().decode(PortalDelivery.self, from: plaintext),
                      delivery.isValid() else { return false }
                deliveryHandler(delivery)
            }
            return true
        } catch { return false }
    }

    public func stop() { queue.async { [self] in finish() } }
    private func finish() {
        guard !stopped else { return }
        stopped = true
        let pending = continuation
        continuation = nil
        pending?.resume(throwing: BastionError.listenerFailed)
        let existing = Array(peers.values)
        peers.removeAll()
        existing.forEach { $0.finish() }
        listener.cancel()
    }
}

private final class PortalBridgePeer: @unchecked Sendable {
    private let connection: NWConnection
    private let port: UInt16
    private let queue: DispatchQueue
    private let consume: @Sendable (Data) -> Bool
    private let close: @Sendable () -> Void
    private var input = Data()
    private var finished = false
    private var responding = false

    init(connection: NWConnection, port: UInt16, queue: DispatchQueue,
         receive: @escaping @Sendable (Data) -> Bool, close: @escaping @Sendable () -> Void) {
        self.connection = connection
        self.port = port
        self.queue = queue
        consume = receive
        self.close = close
    }
    func start() {
        connection.start(queue: queue)
        read()
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finish() }
    }
    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            guard let self, !self.finished, !self.responding else { return }
            if let data { self.input.append(data) }
            guard self.input.count <= 100_000 else { self.respond(413); return }
            if self.parse() { return }
            if complete || error != nil { self.finish() } else { self.read() }
        }
    }
    private func parse() -> Bool {
        guard let marker = input.range(of: Data("\r\n\r\n".utf8)) else {
            if input.count > 8192 { respond(400); return true }
            return false
        }
        guard marker.lowerBound <= 8192, let text = String(data: input[..<marker.lowerBound], encoding: .ascii) else {
            respond(400); return true
        }
        let lines = text.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        guard request.count == 3, request[1] == "/v1/sso", request[2] == "HTTP/1.1" else { respond(400); return true }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { respond(400); return true }
            let name = line[..<colon].lowercased()
            guard headers[name] == nil else { respond(400); return true }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["origin"] == PortalBridge.origin,
              headers["host"] == "127.0.0.1:\(port)", headers["transfer-encoding"] == nil else { respond(403); return true }
        if request[0] == "OPTIONS" {
            guard headers["access-control-request-method"] == "POST",
                  (headers["access-control-request-headers"] ?? "").split(separator: ",").allSatisfy({
                      $0.trimmingCharacters(in: .whitespaces).lowercased() == "content-type"
                  }) else { respond(403); return true }
            respond(204, cors: true)
            return true
        }
        guard request[0] == "POST", headers["content-type"]?.lowercased().hasPrefix("application/json") == true,
              let rawLength = headers["content-length"], rawLength.allSatisfy(\.isNumber),
              let length = Int(rawLength), length > 0, length <= 90_500 else { respond(400); return true }
        let count = input.count - marker.upperBound
        guard count >= length else { return false }
        guard count == length else { respond(400); return true }
        let accepted = consume(Data(input[marker.upperBound...]))
        respond(accepted ? 202 : 400, cors: true)
        return true
    }
    private func respond(_ status: Int, cors: Bool = false) {
        guard !finished, !responding else { return }
        responding = true
        let body = status == 202 ? "{\"accepted\":true}" : ""
        var header = "HTTP/1.1 \(status) Result\r\nConnection: close\r\nCache-Control: no-store\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
        if cors {
            header += "Access-Control-Allow-Origin: \(PortalBridge.origin)\r\nVary: Origin\r\nAccess-Control-Allow-Methods: POST\r\nAccess-Control-Allow-Headers: content-type\r\nAccess-Control-Allow-Private-Network: true\r\n"
        }
        connection.send(content: Data((header + "\r\n" + body).utf8), completion: .contentProcessed { [weak self] _ in self?.finish() })
    }
    func finish() {
        guard !finished else { return }
        finished = true
        connection.cancel()
        input.resetBytes(in: 0..<input.count)
        close()
    }
}
