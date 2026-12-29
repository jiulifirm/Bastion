import Darwin
import Foundation
import Testing
@testable import BastionCore

private func makeMCPTestSocketPath() throws -> String {
    let dir = URL(fileURLWithPath: "/tmp/bastion-mcp-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return dir.appendingPathComponent("mcp.sock").path
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func inc() { lock.lock(); defer { lock.unlock() }; value += 1 }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

@Test("MCP protocol handles handshake, notifications, tool discovery, and error codes")
func mcpProtocolHandshakeAndErrors() async throws {
    let executor: MCPProtocol.ToolExecutor = { name, args in
        .success(["echoTool": .string(name), "argCount": .int(args.count)])
    }

    // 1. initialize
    let initReq = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}"#.utf8)
    let initRespData = try #require(await MCPProtocol.handleMessage(initReq, executeTool: executor))
    let initResp = try JSONValue.decodeJSON(initRespData)
    #expect(initResp["id"] == .int(1))
    #expect(initResp["result"]?["protocolVersion"] == .string("2025-03-26"))
    #expect(initResp["result"]?["serverInfo"]?["name"] == .string("bastion"))

    // 2. notification produces no response
    let notif = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
    #expect(await MCPProtocol.handleMessage(notif, executeTool: executor) == nil)

    // 3. ping
    let pingReq = Data(#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#.utf8)
    let pingRespData = try #require(await MCPProtocol.handleMessage(pingReq, executeTool: executor))
    let pingResp = try JSONValue.decodeJSON(pingRespData)
    #expect(pingResp["id"] == .string("p1"))
    #expect(pingResp["result"] == .object([:]))

    // 4. tools/list contains expected tools and exposes zero credential/secret tools
    let listReq = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
    let listRespData = try #require(await MCPProtocol.handleMessage(listReq, executeTool: executor))
    let listResp = try JSONValue.decodeJSON(listRespData)
    let tools = try #require(listResp["result"]?["tools"]?.arrayValue)
    let names = Set(tools.compactMap { $0["name"]?.stringValue })
    #expect(names == BastionMCPTools.validToolNames)
    #expect(names.contains("get_status"))
    #expect(names.contains("list_resources"))
    #expect(names.contains("probe_tunnel"))
    #expect(names.contains("sync_datagrip"))
    for forbidden in ["password", "totp", "keychain", "secret", "credential", "token"] {
        #expect(!names.contains(where: { $0.lowercased().contains(forbidden) }))
    }

    // 5. tools/call routes valid tool
    let callReq = Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_status","arguments":{}}}"#.utf8)
    let callRespData = try #require(await MCPProtocol.handleMessage(callReq, executeTool: executor))
    let callResp = try JSONValue.decodeJSON(callRespData)
    #expect(callResp["result"]?["isError"] == .bool(false))
    let text = try #require(callResp["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    #expect(text.contains("get_status"))

    // 6. unknown tool & parse error
    let unknownReq = Data(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"dump_keychain"}}"#.utf8)
    let unknownResp = try JSONValue.decodeJSON(try #require(await MCPProtocol.handleMessage(unknownReq, executeTool: executor)))
    #expect(unknownResp["error"]?["code"] == .int(-32602))

    let badJSON = Data("{not-json".utf8)
    let parseResp = try JSONValue.decodeJSON(try #require(await MCPProtocol.handleMessage(badJSON, executeTool: executor)))
    #expect(parseResp["error"]?["code"] == .int(-32700))
}

@Test("MCP control socket enforces 0600 permissions and mutual peer identity checks", .timeLimit(.minutes(1)))
func mcpControlSocketSecurity() throws {
    let path = try makeMCPTestSocketPath()
    defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path) }

    let rejectedCount = AtomicCounter()
    let deniedServer = try MCPControlServer(path: path, peerValidator: { _ in
        rejectedCount.inc()
        return false
    }, handler: { _, _ in
        .success(["shouldNotRun": .bool(true)])
    })
    var info = stat()
    #expect(lstat(path, &info) == 0)
    #expect(info.st_uid == getuid())
    #expect(info.st_mode & 0o777 == 0o600)

    #expect(throws: (any Error).self) {
        _ = try MCPControlClient.call(path: path, tool: "get_status", arguments: [:], serverValidator: { _ in true }, timeoutSeconds: 5)
    }
    #expect(rejectedCount.get() == 1)
    deniedServer.stop()

    // Now test client rejecting untrusted server + accepting trusted server
    let path2 = try makeMCPTestSocketPath()
    defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path2).deletingLastPathComponent().path) }
    let okServer = try MCPControlServer(path: path2, peerValidator: { _ in true }) { tool, args in
        .success([
            "ok": .bool(true),
            "tool": .string(tool),
            "gateway": args["gateway"] ?? .null,
        ])
    }
    defer { okServer.stop() }

    #expect(throws: NativeBridgeError.untrustedPeer) {
        _ = try MCPControlClient.call(path: path2, tool: "get_status", arguments: [:], serverValidator: { _ in false }, timeoutSeconds: 5)
    }

    let result = try MCPControlClient.call(
        path: path2,
        tool: "list_resources",
        arguments: ["gateway": .string(GatewayPolicy.current.host)],
        serverValidator: { _ in true },
        timeoutSeconds: 5
    )
    #expect(!result.isError)
    #expect(result.payload["tool"] == .string("list_resources"))
    #expect(result.payload["gateway"] == .string(GatewayPolicy.current.host))
}

@Test("MCP stdio host answers locally when app is stopped, launches on demand, and flushes responses before EOF exit", .timeLimit(.minutes(1)))
func mcpStdioHostLifecycle() async throws {
    let path = try makeMCPTestSocketPath()
    defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path) }

    var inPipe: [Int32] = [0, 0]
    var outPipe: [Int32] = [0, 0]
    #expect(Darwin.pipe(&inPipe) == 0)
    #expect(Darwin.pipe(&outPipe) == 0)

    let inReadFD = inPipe[0]
    let inWriteFD = inPipe[1]
    let outReadFD = outPipe[0]
    let outWriteFD = outPipe[1]

    let launched = AtomicCounter()
    let serverHolder = ManagedServerBox()
    let endedSignal = AsyncSignal()

    let host = MCPStdioHost(
        socketPath: path,
        input: inReadFD,
        output: outWriteFD,
        serverValidator: { _ in true },
        launch: { _ in
            launched.inc()
            let srv = try MCPControlServer(path: path, peerValidator: { _ in true }) { tool, _ in
                .success(["ok": .bool(true), "appRunning": .bool(true), "handledTool": .string(tool)])
            }
            serverHolder.set(srv)
        },
        ended: {
            Darwin.close(outWriteFD)
            endedSignal.signal()
        }
    )
    host.start()

    let requests = [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#,
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_status","arguments":{}}}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_resources","arguments":{}}}"#,
        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"launch_app","arguments":{}}}"#,
    ].joined(separator: "\n") + "\n"

    // Write requests sequentially with a small pause so order between stopped -> launch_app is deterministic.
    for line in requests.split(separator: "\n") {
        let data = Data((String(line) + "\n").utf8)
        data.withUnsafeBytes { _ = Darwin.write(inWriteFD, $0.baseAddress, data.count) }
        try await Task.sleep(for: .milliseconds(80))
    }
    Darwin.close(inWriteFD)

    await endedSignal.wait()
    Darwin.close(inReadFD)

    var rawOut = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = Darwin.read(outReadFD, &buf, buf.count)
        if n <= 0 { break }
        rawOut.append(contentsOf: buf[0..<n])
    }
    Darwin.close(outReadFD)
    serverHolder.stop()

    let lines = String(decoding: rawOut, as: UTF8.self)
        .split(separator: "\n")
        .compactMap { try? JSONValue.decodeJSON(Data($0.utf8)) }
    #expect(lines.count == 4)

    let byID = Dictionary(uniqueKeysWithValues: lines.compactMap { msg -> (Int, JSONValue)? in
        guard let id = msg["id"]?.intValue else { return nil }
        return (id, msg)
    })
    #expect(byID[1]?["result"]?["serverInfo"]?["name"] == .string("bastion"))

    // id 2: get_status when app not running -> graceful appRunning=false (not an error)
    let statusText = try #require(byID[2]?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    let statusPayload = try JSONValue.decodeJSON(Data(statusText.utf8))
    #expect(byID[2]?["result"]?["isError"] == .bool(false))
    #expect(statusPayload["appRunning"] == .bool(false))

    // id 3: list_resources when app not running -> app-not-running error
    #expect(byID[3]?["result"]?["isError"] == .bool(true))
    let resText = try #require(byID[3]?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    #expect(resText.contains("app-not-running"))

    // id 4: launch_app launches server and returns running status
    #expect(launched.get() == 1)
    #expect(byID[4]?["result"]?["isError"] == .bool(false))
    let launchText = try #require(byID[4]?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
    let launchPayload = try JSONValue.decodeJSON(Data(launchText.utf8))
    #expect(launchPayload["appRunning"] == .bool(true))
}

private final class ManagedServerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var server: MCPControlServer?
    func set(_ srv: MCPControlServer) { lock.lock(); defer { lock.unlock() }; server = srv }
    func stop() { lock.lock(); let s = server; server = nil; lock.unlock(); s?.stop() }
}

private final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var continuation: CheckedContinuation<Void, Never>?

    func signal() {
        lock.lock()
        done = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }

    func wait() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if done {
                lock.unlock()
                cont.resume()
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }
}
