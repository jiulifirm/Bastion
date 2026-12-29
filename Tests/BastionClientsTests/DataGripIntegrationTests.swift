import BastionCore
import Foundation
import Testing
@testable import BastionClients

@Test("Opt-in real DataGrip CLI: PasswordSafe handoff and stable UUID",
      .enabled(if: ProcessInfo.processInfo.environment["BASTION_DATAGRIP_TEST_PROJECT"] != nil))
func actualDataGripCLI() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["BASTION_DATAGRIP_TEST_PROJECT"])
    #expect(!DataGripBridge.isRunning)
    let project = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let fields = ["action": "db", "type": "8", "yxzIp": "127.0.0.1", "sessionId": "OFFLINE-CLI-TEST",
                  "username": "offline-check", "password": "OFFLINE-NONLIVE-PASSWORD", "dbIp": "192.0.2.200",
                  "dbPort": "3306", "dbname": "bastion_cli_test"]
    let session = try DatabaseSession(fields: fields, allowedGateway: "127.0.0.1")
    let first = try await DataGripBridge.synchronize(session: session, localPort: 19080, project: project)
    do {
        let second = try await DataGripBridge.synchronize(session: session, localPort: 19081, project: project)
        #expect(first == second)
        let list = try await CommandRunner.run(URL(fileURLWithPath: "/Applications/DataGrip.app/Contents/MacOS/datagrip"),
                                              arguments: ["dataSources", "list", "-p", project.path, "-o", "/dev/stdout"])
        let root = try #require(JSONSerialization.jsonObject(with: list) as? [String: Any])
        let sources = try #require(root["dataSources"] as? [[String: Any]])
        let source = try #require(sources.first { $0["id"] as? String == first })
        #expect(source["url"] as? String == "jdbc:mysql://127.0.0.1:19081/bastion_cli_test")
        try await removeTestSource(first, project: project)
    } catch {
        try await removeTestSource(first, project: project)
        throw error
    }
}

private func removeTestSource(_ id: String, project: URL) async throws {
    let action = try JSONSerialization.data(withJSONObject: ["actions": [["deleteDataSource": ["filters": [["id": id]]]]]])
    let output = try await CommandRunner.run(URL(fileURLWithPath: "/Applications/DataGrip.app/Contents/MacOS/datagrip"),
                                            arguments: ["dataSources", "manage", "-p", project.path,
                                                        "-i", "/dev/stdin", "-o", "/dev/stdout"], input: action)
    let root = try #require(JSONSerialization.jsonObject(with: output) as? [String: Any])
    let results = try #require(root["results"] as? [[String: Any]])
    #expect(results.count == 1 && results[0]["error"] == nil)
}
