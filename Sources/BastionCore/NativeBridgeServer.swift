import Darwin
import Foundation

public enum NativePortalDelivery: Sendable {
    case uri(String, gateway: GatewayPolicy)
    case structured(PortalDelivery, gateway: GatewayPolicy)
}

public final class NativeBridgeServer: @unchecked Sendable {
    public let instance = UUID().uuidString
    private let path: String
    private let origin: String
    private let queue = DispatchQueue(label: "bastion.native-server")
    private let listener: DispatchSourceRead
    private let delivery: @Sendable (NativePortalDelivery) -> Void
    private let connection: @Sendable (Bool) -> Void
    private let peerValidator: @Sendable (pid_t) -> Bool
    private var peers: [UUID: NativeSocketPeer] = [:]
    private var authenticated: Set<UUID> = []
    private var privateGatewayPeers: Set<UUID> = []
    private var resourceKeys: [String] = []
    private var pending: [String: Pending] = [:]
    private var stopped = false
    private var requestTimes: [UUID: [TimeInterval]] = [:]
    private var acknowledgements: [UUID: [String: Bool]] = [:]
    private struct Pending {
        let peer: UUID
        let gateway: String
        let continuation: CheckedContinuation<String, any Error>
        let timer: DispatchWorkItem
    }

    public init(path: String = NativeSocket.path, origin: String,
                peerValidator: @escaping @Sendable (pid_t) -> Bool,
                connection: @escaping @Sendable (Bool) -> Void,
                delivery: @escaping @Sendable (NativePortalDelivery) -> Void) throws {
        self.path = path; self.origin = origin; self.connection = connection; self.delivery = delivery
        self.peerValidator = peerValidator
        try NativeSocket.prepareDirectory(URL(fileURLWithPath: path).deletingLastPathComponent())
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFSOCK else { throw NativeBridgeError.untrustedPeer }
            if let fd = try? NativeSocket.connect(path) { Darwin.close(fd); throw NativeBridgeError.occupied }
            guard Darwin.unlink(path) == 0 else { throw NativeBridgeError.unavailable }
        }
        var address = try NativeSocket.address(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NativeBridgeError.unavailable }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 4) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            Darwin.close(fd); if bound == 0 { Darwin.unlink(path) }; throw NativeBridgeError.unavailable
        }
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        listener.setCancelHandler { Darwin.close(fd); Darwin.unlink(path) }
        listener.setEventHandler { [weak self] in self?.accept(fd) }
        listener.activate()
    }

    private func accept(_ fd: Int32) {
        while !stopped {
            let accepted = Darwin.accept(fd, nil, nil)
            guard accepted >= 0 else { return }
            var uid = uid_t(0), gid = gid_t(0)
            guard peers.count < 4, getpeereid(accepted, &uid, &gid) == 0, uid == getuid(),
                  let pid = NativeSocket.peerPID(accepted), peerValidator(pid) else {
                Darwin.close(accepted); continue
            }
            let peer = NativeSocketPeer(accepted)
            peers[peer.id] = peer
            peer.read(message: { [weak self] data in
                self?.queue.async { [weak self] in self?.receive(data, peer: peer) }
            }, closed: { [weak self] in self?.queue.async { [weak self] in self?.remove(peer.id) } })
            queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                if self?.authenticated.contains(peer.id) != true { peer.stop() }
            }
        }
    }

    private func state(reason: String) -> Data {
        (try? NativeMessageIO.encode(["type": "state", "available": true, "instance": instance,
                                     "resourceKeys": resourceKeys, "reason": reason,
                                     "gateways": GatewayPolicy.supported.map(\.host)])) ?? Data()
    }
    private func receive(_ data: Data, peer: NativeSocketPeer) {
        guard !stopped, peers[peer.id] != nil, let value = try? NativeMessageIO.object(data),
              let type = value["type"] as? String else { peer.stop(); return }
        if !authenticated.contains(peer.id) {
            guard type == "hello", value["origin"] as? String == origin else { peer.stop(); return }
            authenticated.insert(peer.id)
            try? peer.send(state(reason: "connected"))
            connection(true)
            return
        }
        guard let id = NativeMessageIO.validID(value["id"]) else { peer.stop(); return }
        let now = ProcessInfo.processInfo.systemUptime
        var recent = (requestTimes[peer.id] ?? []).filter { now - $0 < 60 }
        guard recent.count < 120 else { peer.stop(); return }
        recent.append(now); requestTimes[peer.id] = recent
        if type == "result" {
            guard let item = pending[id], item.peer == peer.id,
                  let outcome = value["outcome"] as? String,
                  ["ready", "needs-login", "logged-in", "partial", "needs-interaction", "busy"].contains(outcome) else { return }
            pending.removeValue(forKey: id)
            item.timer.cancel()
            guard gateway(in: value)?.host == item.gateway else {
                item.continuation.resume(throwing: NativeBridgeError.invalidMessage)
                return
            }
            if item.gateway == GatewayPolicy.privateCloud.host { privateGatewayPeers.insert(peer.id) }
            item.continuation.resume(returning: outcome)
            return
        }
        guard type == "delivery", let gateway = gateway(in: value),
              let payload = value["payload"] as? String, payload.utf8.count <= 65_536 else {
            reply(peer, id: id, ok: false); return
        }
        if let previous = acknowledgements[peer.id]?[id] { reply(peer, id: id, ok: previous); return }
        if payload.hasPrefix("ssosecdb://") { delivery(.uri(payload, gateway: gateway)) }
        else if let message = try? JSONDecoder().decode(PortalDelivery.self, from: Data(payload.utf8)), message.isValid(for: gateway) {
            delivery(.structured(message, gateway: gateway))
        } else { reply(peer, id: id, ok: false); return }
        reply(peer, id: id, ok: true)
    }
    private func gateway(in message: [String: Any]) -> GatewayPolicy? {
        guard let value = message["gateway"] else { return .current }
        guard let host = value as? String else { return nil }
        return GatewayPolicy.resolve(host)
    }
    private func reply(_ peer: NativeSocketPeer, id: String, ok: Bool) {
        if acknowledgements[peer.id, default: [:]].count >= 128 { acknowledgements[peer.id] = [:] }
        acknowledgements[peer.id, default: [:]][id] = ok
        if let data = try? NativeMessageIO.encode(["type": "response", "id": id, "ok": ok]) { try? peer.send(data) }
    }

    public func updateResourceKeys(_ keys: [String]) {
        queue.async { [self] in
            guard !stopped, keys.count <= 512, keys.allSatisfy({ $0.utf8.count <= 1024 }),
                  let encoded = try? NativeMessageIO.encode(["resourceKeys": keys]),
                  encoded.count <= NativeMessageIO.maximumLength - 1024 else { return }
            resourceKeys = keys
            let data = state(reason: "connections")
            for id in authenticated { try? peers[id]?.send(data) }
        }
    }

    public func execute(action: String, login: Data? = nil, connectMySQL: Bool = false,
                        foreground: Bool = false, gateway: String = GatewayPolicy.current.host) async throws -> String {
        guard ["prepare", "connect", "login"].contains(action), GatewayPolicy.resolve(gateway) != nil else {
            throw NativeBridgeError.invalidMessage
        }
        if let login {
            let value = try NativeMessageIO.object(login)
            guard action == "login", login.count <= 16_384, value["otpInput"] == nil, value["seed"] == nil,
                  Set(value.keys).isSubset(of: ["username", "password", "requiresTotp", "totp", "expiresAt"]) else {
                throw NativeBridgeError.invalidMessage
            }
        }
        for _ in 0..<80 {
            try Task.checkCancellation()
            let ready = await withCheckedContinuation { continuation in
                queue.async { [self] in continuation.resume(returning: !authenticated.isEmpty && !stopped) }
            }
            if ready { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !stopped, authenticated.count == 1, let peerID = authenticated.first, let peer = peers[peerID] else {
                    continuation.resume(throwing: NativeBridgeError.unavailable); return
                }
                // Only a peer that answered a private-gateway command can receive its credentials.
                guard gateway == GatewayPolicy.current.host || action == "prepare" || privateGatewayPeers.contains(peerID) else {
                    continuation.resume(throwing: NativeBridgeError.unavailable); return
                }
                guard pending.isEmpty else { continuation.resume(throwing: NativeBridgeError.busy); return }
                let id = UUID().uuidString
                let timer = DispatchWorkItem { [weak self] in
                    guard let self, let item = self.pending.removeValue(forKey: id) else { return }
                    item.continuation.resume(throwing: NativeBridgeError.timedOut)
                }
                var value: [String: Any] = ["type": "command", "id": id, "action": action,
                                          "connectMySQL": connectMySQL, "foreground": foreground, "gateway": gateway]
                if let login { value["login"] = String(decoding: login, as: UTF8.self) }
                do {
                    var bytes = try NativeMessageIO.encode(value)
                    defer { bytes.resetBytes(in: 0..<bytes.count) }
                    try peer.send(bytes)
                    pending[id] = Pending(peer: peerID, gateway: gateway, continuation: continuation, timer: timer)
                    queue.asyncAfter(deadline: .now() + 180, execute: timer)
                } catch { continuation.resume(throwing: NativeBridgeError.disconnected) }
            }
        }
    }

    private func remove(_ id: UUID) {
        peers.removeValue(forKey: id)
        authenticated.remove(id)
        privateGatewayPeers.remove(id)
        requestTimes.removeValue(forKey: id); acknowledgements.removeValue(forKey: id)
        for key in pending.keys.filter({ pending[$0]?.peer == id }) {
            if let item = pending.removeValue(forKey: key) {
                item.timer.cancel(); item.continuation.resume(throwing: NativeBridgeError.disconnected)
            }
        }
        connection(!authenticated.isEmpty)
    }
    public func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true; listener.cancel()
            for peer in peers.values { peer.stop() }
            for item in pending.values { item.timer.cancel(); item.continuation.resume(throwing: NativeBridgeError.disconnected) }
            pending.removeAll()
        }
    }
    deinit { listener.cancel() }
}
