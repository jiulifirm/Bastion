import BastionCore
import Foundation
import Testing
@testable import BastionClients

private func fields(type: String = "8") -> [String: String] {
    ["action": "db", "type": type, "yxzIp": "127.0.0.1", "sessionId": "OFFLINE-TICKET",
     "username": "offline-user", "password": "OFFLINE-PASSWORD", "dbIp": "192.0.2.2",
     "dbPort": "3306", "dbname": "example", "proxyPort": "2222"]
}

@Test("DataGrip receives secrets only in the supported auth payload")
func dataGripPayload() throws {
    let session = try DatabaseSession(fields: fields(), allowedGateway: "127.0.0.1")
    let data = try DataGripBridge.action(session: session, localPort: 19001, sourceID: "managed-uuid", customDriverID: nil)
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let actions = try #require(root["actions"] as? [[String: Any]])
    let action = try #require(actions.first?["modifyDataSource"] as? [String: Any])
    #expect((action["filter"] as? [String: String])?["id"] == "managed-uuid")
    let url = try #require(action["url"] as? String)
    #expect(url == "jdbc:mysql://127.0.0.1:19001/example")
    #expect(!url.contains(session.username) && !url.contains(session.password))
    let auth = try #require(action["auth"] as? [String: Any])
    #expect(auth["authProviderId"] as? String == "user-pass")
    #expect((auth["authParams"] as? [String: String])?["password"] == "OFFLINE-PASSWORD")
}

@Test("Oracle SID semantics and custom-driver requirement")
func driverSemantics() throws {
    var value = fields(type: "10")
    value["dbServiceType"] = "2"
    let oracle = try DatabaseSession(fields: value, allowedGateway: "127.0.0.1")
    #expect(try DataGripBridge.jdbcURL(session: oracle, port: 19002) == "jdbc:oracle:thin:@127.0.0.1:19002:example")
    let dm = try DatabaseSession(fields: fields(type: "15"), allowedGateway: "127.0.0.1")
    #expect(throws: ClientError.missingDriver) {
        try DataGripBridge.action(session: dm, localPort: 19003, sourceID: nil, customDriverID: nil)
    }
}

@Test("Real child process exchanges stdin/stdout without a file or shell")
func processPipes() async throws {
    let payload = Data(repeating: 42, count: 200_000)
    let output = try await CommandRunner.run(URL(fileURLWithPath: "/bin/cat"), arguments: [], input: payload, timeout: 5)
    #expect(output == payload)
}

@Test("Owned child process has a bounded timeout")
func processTimeout() async {
    await #expect(throws: ClientError.timedOut) {
        try await CommandRunner.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.05)
    }
}

@Test("Askpass credential is one-use and stored only in memory")
func brokerRoundTrip() async throws {
    let broker = try AskpassBroker(secret: "OFFLINE-ONE-USE", executable: URL(fileURLWithPath: "/bin/false"))
    defer { broker.stop() }
    let wrapper = try String(contentsOf: broker.helper, encoding: .utf8)
    #expect(!wrapper.contains("OFFLINE-ONE-USE"))
    let attributes = try FileManager.default.attributesOfItem(atPath: broker.helper.deletingLastPathComponent().path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    let credential = try await Task.detached { try AskpassBroker.receive(socketPath: broker.socketPath) }.value
    #expect(credential == Data("OFFLINE-ONE-USE".utf8))
    broker.stop()
    #expect(throws: ClientError.credentialUnavailable) { try AskpassBroker.receive(socketPath: broker.socketPath) }
}

@Test("File transfer rejects batch-command injection and keeps tickets out of URLs")
func safeTransferArguments() throws {
    #expect(throws: ClientError.invalidPath) { try FileTransferClient.safePath("file\nbye") }
    #expect(try FileTransferClient.safePath("-file") == "./-file")
    #expect(FileTransferClient.quote("a\"b\\c") == "\"a\\\"b\\\\c\"")
    let ftp = try FileSession(fields: fields(type: "4"), allowedGateway: "127.0.0.1")
    let config = try FileTransferClient.ftpConfig(ftp, path: "/a file.txt")
    let lines = try #require(String(data: config, encoding: .utf8)).split(separator: "\n")
    #expect(lines[0].contains("ftp://127.0.0.1:2222/a%20file.txt"))
    #expect(!lines[0].contains(ftp.ticket))
}

@Test("Batch DataGrip synchronization keeps existing UUIDs and leaves unrelated sources alone")
func dataGripBatchPayload() throws {
    let first = try DatabaseSession(fields: fields(), allowedGateway: "127.0.0.1")
    var next = fields()
    next["dbIp"] = "192.0.2.3"
    let second = try DatabaseSession(fields: next, allowedGateway: "127.0.0.1")
    let connections = [DataGripBridge.Connection(session: first, localPort: 33060),
                       DataGripBridge.Connection(session: second, localPort: 33061)]
    let sources: [[String: Any]] = [
        ["name": first.sourceName, "id": "preserved-uuid", "url": "jdbc:mysql://127.0.0.1:49999/example"],
        ["name": "USER-OWNED", "id": "unrelated-uuid", "url": "jdbc:mysql://192.0.2.100:3306/"],
    ]
    let (data, ids) = try DataGripBridge.batchAction(connections: connections, sources: sources, customDriverID: nil)
    #expect(ids == ["preserved-uuid", nil])
    let document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let actions = try #require(document["actions"] as? [[String: Any]])
    #expect(actions.count == 2)
    let modify = try #require(actions[0]["modifyDataSource"] as? [String: Any])
    #expect((modify["filter"] as? [String: String])?["id"] == "preserved-uuid")
    #expect(modify["url"] as? String == "jdbc:mysql://127.0.0.1:33060/example")
    #expect(actions[1]["createDataSource"] != nil)
    #expect(!String(decoding: data, as: UTF8.self).contains("unrelated-uuid"))
    #expect(throws: ClientError.invalidResponse) {
        try DataGripBridge.batchAction(connections: [connections[0], connections[0]], sources: sources, customDriverID: nil)
    }
}
