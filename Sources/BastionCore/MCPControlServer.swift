import Darwin
import Foundation

/// Private local Unix-socket RPC server hosted inside Bastion.app for the `--mcp` stdio bridge.
/// Enforces 0700 directory, 0600 socket, same-UID peer credentials, and code-signature identity checks.
public final class MCPControlServer: @unchecked Sendable {
    public typealias ToolHandler = @Sendable (_ tool: String, _ arguments: [String: JSONValue]) async -> MCPToolResult

    private let path: String
    private let queue = DispatchQueue(label: "bastion.mcp-server")
    private let listener: DispatchSourceRead
    private let peerValidator: @Sendable (pid_t) -> Bool
    private let handler: ToolHandler
    private var peers: [UUID: NativeSocketPeer] = [:]
    private var requestTimes: [UUID: [TimeInterval]] = [:]
    private var stopped = false

    public init(path: String = NativeSocket.mcpPath,
                peerValidator: @escaping @Sendable (pid_t) -> Bool,
                handler: @escaping ToolHandler) throws {
        self.path = path
        self.peerValidator = peerValidator
        self.handler = handler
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
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 4) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            Darwin.close(fd)
            if bound == 0 { Darwin.unlink(path) }
            throw NativeBridgeError.unavailable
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
                Darwin.close(accepted)
                continue
            }
            let peer = NativeSocketPeer(accepted)
            peers[peer.id] = peer
            peer.read(message: { [weak self] data in
                self?.queue.async { [weak self] in self?.receive(data, peer: peer) }
            }, closed: { [weak self] in
                self?.queue.async { [weak self] in self?.remove(peer.id) }
            })
        }
    }

    private func receive(_ data: Data, peer: NativeSocketPeer) {
        guard !stopped, peers[peer.id] != nil else { peer.stop(); return }
        let now = ProcessInfo.processInfo.systemUptime
        var recent = (requestTimes[peer.id] ?? []).filter { now - $0 < 60 }
        guard recent.count < 120 else { peer.stop(); return }
        recent.append(now)
        requestTimes[peer.id] = recent

        guard let message = try? JSONValue.decodeJSON(data),
              case .object(let obj) = message,
              let id = obj["id"]?.stringValue, UUID(uuidString: id) != nil,
              let tool = obj["tool"]?.stringValue, BastionMCPTools.validToolNames.contains(tool) else {
            peer.stop()
            return
        }
        let arguments = obj["arguments"]?.objectValue ?? [:]
        let handler = self.handler
        Task {
            let result = await handler(tool, arguments)
            let response: JSONValue = .object([
                "id": .string(id),
                "isError": .bool(result.isError),
                "payload": result.payload,
            ])
            if let encoded = try? response.encodedJSON(pretty: false),
               encoded.count <= NativeMessageIO.maximumLength {
                try? peer.send(encoded)
            } else {
                let fallback: JSONValue = .object([
                    "id": .string(id),
                    "isError": .bool(true),
                    "payload": .object([
                        "ok": .bool(false),
                        "code": .string("response-too-large"),
                        "message": .string("MCP response exceeded the local IPC frame limit."),
                    ]),
                ])
                if let encoded = try? fallback.encodedJSON(pretty: false) {
                    try? peer.send(encoded)
                }
            }
        }
    }

    private func remove(_ id: UUID) {
        peers.removeValue(forKey: id)
        requestTimes.removeValue(forKey: id)
    }

    public func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            listener.cancel()
            for peer in peers.values { peer.stop() }
            peers.removeAll()
            requestTimes.removeAll()
        }
    }

    deinit { listener.cancel() }
}

/// Client used by `Bastion --mcp` to forward one tool invocation to the running Bastion.app over `mcp.sock`.
public enum MCPControlClient {
    public static func call(
        path: String = NativeSocket.mcpPath,
        tool: String,
        arguments: [String: JSONValue],
        serverValidator: @Sendable (pid_t) -> Bool,
        timeoutSeconds: Int = 200
    ) throws -> MCPToolResult {
        let fd = try NativeSocket.connect(path)
        defer { Darwin.close(fd) }
        guard let pid = NativeSocket.peerPID(fd), serverValidator(pid) else {
            throw NativeBridgeError.untrustedPeer
        }
        var recvTimeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recvTimeout, socklen_t(MemoryLayout<timeval>.size))

        let requestID = UUID().uuidString
        let request: JSONValue = .object([
            "id": .string(requestID),
            "tool": .string(tool),
            "arguments": .object(arguments),
        ])
        let requestData = try request.encodedJSON(pretty: false)
        try NativeMessageIO.write(requestData, to: fd)

        guard let responseData = try NativeMessageIO.read(from: fd) else {
            throw NativeBridgeError.disconnected
        }
        let decoded = try JSONValue.decodeJSON(responseData)
        guard case .object(let obj) = decoded,
              obj["id"]?.stringValue == requestID,
              let payload = obj["payload"] else {
            throw NativeBridgeError.invalidMessage
        }
        let isError = obj["isError"]?.boolValue ?? false
        return MCPToolResult(payload: payload, isError: isError)
    }

    public static func isReachable(path: String = NativeSocket.mcpPath, serverValidator: @Sendable (pid_t) -> Bool) -> Bool {
        guard let fd = try? NativeSocket.connect(path) else { return false }
        defer { Darwin.close(fd) }
        guard let pid = NativeSocket.peerPID(fd) else { return false }
        return serverValidator(pid)
    }
}
