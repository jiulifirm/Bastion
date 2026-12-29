import Darwin
import Foundation

/// Newline-delimited JSON-RPC 2.0 MCP Stdio host (`Bastion --mcp`).
/// Responds to handshake and tool discovery locally, and proxies tool calls over `mcp.sock` with mutual code-signature checks.
public final class MCPStdioHost: @unchecked Sendable {
    public static let maxLineBytes = 131_072

    private let socketPath: String
    private let input: Int32
    private let output: Int32
    private let serverValidator: @Sendable (pid_t) -> Bool
    private let launch: @Sendable (Bool) async throws -> Void
    private let ended: @Sendable () -> Void
    private let writeLock = NSLock()
    private let inFlight = DispatchGroup()
    private var outputClosed = false

    public init(
        socketPath: String = NativeSocket.mcpPath,
        input: Int32 = STDIN_FILENO,
        output: Int32 = STDOUT_FILENO,
        serverValidator: @escaping @Sendable (pid_t) -> Bool,
        launch: @escaping @Sendable (Bool) async throws -> Void,
        ended: @escaping @Sendable () -> Void
    ) {
        self.socketPath = socketPath
        self.input = input
        self.output = output
        self.serverValidator = serverValidator
        self.launch = launch
        self.ended = ended
    }

    public func start() {
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            readLoop()
            inFlight.wait()
            ended()
        }
    }

    private func readLoop() {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let received = Darwin.read(input, &chunk, chunk.count)
            if received < 0 {
                if errno == EINTR { continue }
                break
            }
            if received == 0 {
                if !buffer.isEmpty {
                    dispatchLine(buffer)
                }
                break
            }
            buffer.append(contentsOf: chunk[0..<received])
            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                var line = Data(buffer[..<newlineIndex])
                buffer.removeSubrange(...newlineIndex)
                if line.last == 0x0D { line.removeLast() }
                if !line.isEmpty {
                    dispatchLine(line)
                }
            }
            if buffer.count > Self.maxLineBytes {
                buffer.removeAll(keepingCapacity: false)
                if let err = MCPProtocol.encodeError(id: .null, code: -32600, message: "Message exceeded maximum line size") {
                    writeLine(err)
                }
            }
        }
    }

    private func dispatchLine(_ line: Data) {
        inFlight.enter()
        Task { [self] in
            defer { inFlight.leave() }
            if let response = await MCPProtocol.handleMessage(line, executeTool: { [self] name, arguments in
                await executeTool(name: name, arguments: arguments)
            }) {
                writeLine(response)
            }
        }
    }

    private func executeTool(name: String, arguments: [String: JSONValue]) async -> MCPToolResult {
        if name == "launch_app" {
            let activate = arguments["activate"]?.boolValue ?? false
            if MCPControlClient.isReachable(path: socketPath, serverValidator: serverValidator) {
                if let status = try? await callServer(tool: "get_status", arguments: [:]) {
                    return status
                }
                return .success(["ok": .bool(true), "appRunning": .bool(true), "alreadyRunning": .bool(true)])
            }
            do {
                try await launch(activate)
            } catch {
                return .failure(code: "launch-failed", message: "无法启动 Bastion.app，请确认应用已安装。")
            }
            for _ in 0..<50 {
                if MCPControlClient.isReachable(path: socketPath, serverValidator: serverValidator) {
                    if let status = try? await callServer(tool: "get_status", arguments: [:]) {
                        return status
                    }
                    return .success(["ok": .bool(true), "appRunning": .bool(true), "launched": .bool(true)])
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            return .failure(code: "launch-timeout", message: "已触发启动 Bastion.app，但等待控制通道就绪超时。")
        }

        do {
            return try await callServer(tool: name, arguments: arguments)
        } catch NativeBridgeError.untrustedPeer {
            return .failure(
                code: "untrusted-peer",
                message: "已拒绝连接到签名不匹配的 Bastion 进程，请重启 Bastion.app 或重新构建安装。"
            )
        } catch NativeBridgeError.unavailable {
            if name == "get_status" {
                return .success([
                    "ok": .bool(true),
                    "appRunning": .bool(false),
                    "message": .string("Bastion.app 当前未运行，可调用 launch_app 启动。"),
                ])
            }
            return .failure(
                code: "app-not-running",
                message: "Bastion.app 当前未运行，请先调用 launch_app 启动应用。",
                extra: ["appRunning": .bool(false)]
            )
        } catch NativeBridgeError.disconnected {
            return .failure(code: "disconnected", message: "与 Bastion.app 的本地控制连接中断，请重试。")
        } catch {
            return .failure(code: "ipc-error", message: "本地控制通道调用失败。")
        }
    }

    private func callServer(tool: String, arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let path = self.socketPath
        let validator = self.serverValidator
        return try await Task.detached(priority: .userInitiated) {
            try MCPControlClient.call(path: path, tool: tool, arguments: arguments, serverValidator: validator)
        }.value
    }

    private func writeLine(_ data: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !outputClosed else { return }
        var frame = data
        frame.append(0x0A)
        let ok = frame.withUnsafeBytes { bytes -> Bool in
            var offset = 0
            while offset < frame.count {
                let sent = Darwin.write(output, bytes.baseAddress!.advanced(by: offset), frame.count - offset)
                if sent < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
        if !ok {
            outputClosed = true
        }
    }
}
