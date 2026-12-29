import AppKit
import BastionCore
import Foundation

public enum DataGripBridge {
    public static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.jetbrains.datagrip").isEmpty
    }

    public struct Connection: Sendable {
        public let session: DatabaseSession
        public let localPort: UInt16
        public init(session: DatabaseSession, localPort: UInt16) { self.session = session; self.localPort = localPort }
    }

    public static func synchronize(session: DatabaseSession, localPort: UInt16, project: URL,
                                   customDriverID: String? = nil) async throws -> String {
        let ids = try await synchronize(connections: [Connection(session: session, localPort: localPort)],
                                        project: project, customDriverID: customDriverID)
        guard let id = ids.first else { throw ClientError.invalidResponse }
        return id
    }

    public static func synchronize(connections: [Connection], project: URL,
                                   customDriverID: String? = nil) async throws -> [String] {
        guard !isRunning else { throw ClientError.running }
        let launcher = URL(fileURLWithPath: "/Applications/DataGrip.app/Contents/MacOS/datagrip")
        guard FileManager.default.isExecutableFile(atPath: launcher.path),
              FileManager.default.fileExists(atPath: project.path), !connections.isEmpty else { throw ClientError.unavailable }
        let raw = try await CommandRunner.run(launcher, arguments: [
            "dataSources", "list", "-p", project.path, "-o", "/dev/stdout",
        ])
        guard let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let sources = root["dataSources"] as? [[String: Any]] else { throw ClientError.invalidResponse }
        var (input, existingIDs) = try batchAction(connections: connections, sources: sources, customDriverID: customDriverID)
        defer { input.resetBytes(in: 0..<input.count) }
        guard !isRunning else { throw ClientError.running }
        let result = try await CommandRunner.run(launcher, arguments: [
            "dataSources", "manage", "-p", project.path, "-i", "/dev/stdin", "-o", "/dev/stdout",
        ], input: input)
        guard let document = try? JSONSerialization.jsonObject(with: result) as? [String: Any],
              let results = document["results"] as? [[String: Any]], results.count == connections.count else {
            throw ClientError.invalidResponse
        }
        return try zip(results, existingIDs).map { item, existing in
            guard item["error"] == nil, let value = item["result"] as? [String: Any],
                  let updated = value[existing == nil ? "createdDataSource" : "modifiedDataSource"] as? [String: Any],
                  let id = updated["id"] as? String, existing == nil || existing == id else { throw ClientError.invalidResponse }
            return id
        }
    }

    static func batchAction(connections: [Connection], sources: [[String: Any]],
                            customDriverID: String?) throws -> (Data, [String?]) {
        guard !connections.isEmpty, Set(connections.map { $0.session.sourceName }).count == connections.count else {
            throw ClientError.invalidResponse
        }
        var actions: [Any] = [], ids: [String?] = []
        for connection in connections {
            let matches = sources.filter { $0["name"] as? String == connection.session.sourceName }
            guard matches.count <= 1 else { throw ClientError.invalidResponse }
            if let existing = matches.first {
                guard let url = existing["url"] as? String, managedURL(url, kind: connection.session.kind),
                      existing["id"] is String else { throw ClientError.invalidResponse }
            }
            let id = matches.first?["id"] as? String
            var data = try action(session: connection.session, localPort: connection.localPort,
                                  sourceID: id, customDriverID: customDriverID)
            defer { data.resetBytes(in: 0..<data.count) }
            guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let commands = document["actions"] as? [Any] else { throw ClientError.invalidResponse }
            actions.append(contentsOf: commands)
            ids.append(id)
        }
        return (try JSONSerialization.data(withJSONObject: ["actions": actions]), ids)
    }

    static func action(session: DatabaseSession, localPort: UInt16, sourceID: String?, customDriverID: String?) throws -> Data {
        guard localPort > 0 else { throw ClientError.invalidPath }
        let driver: String
        switch session.kind {
        case .mysql: driver = "mysql.8"
        case .postgresql: driver = "postgresql"
        case .sqlServer: driver = "sqlserver.ms"
        case .oracle: driver = "oracle.19"
        case .db2: driver = "db2.11"
        case .gaussDB, .dm:
            guard let customDriverID, !customDriverID.isEmpty else { throw ClientError.missingDriver }
            driver = customDriverID
        }
        var value: [String: Any] = [
            "name": session.sourceName, "driverId": driver,
            "url": try jdbcURL(session: session, port: localPort),
            "auth": ["authProviderId": "user-pass", "authParams": ["user": session.username, "password": session.password]],
        ]
        if session.kind == .oracle, session.oracleRole == "2" || session.oracleRole == "3" {
            value["connectionParams"] = ["internal_logon": session.oracleRole == "2" ? "sysdba" : "sysoper"]
        }
        if let sourceID { value["filter"] = ["id": sourceID] }
        return try JSONSerialization.data(withJSONObject: ["actions": [[
            sourceID == nil ? "createDataSource" : "modifyDataSource": value,
        ]]])
    }

    static func jdbcURL(session: DatabaseSession, port: UInt16) throws -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let db = session.database.addingPercentEncoding(withAllowedCharacters: allowed) else { throw ClientError.invalidPath }
        let host = "127.0.0.1:\(port)"
        switch session.kind {
        case .mysql: return "jdbc:mysql://\(host)/\(db)"
        case .postgresql: return "jdbc:postgresql://\(host)/\(db)"
        case .gaussDB: return "jdbc:gaussdb://\(host)/\(db)"
        case .dm: return "jdbc:dm://\(host)" + (db.isEmpty ? "" : "?schema=\(db)")
        case .db2: return "jdbc:db2://\(host)/\(db)"
        case .sqlServer:
            guard !session.database.contains(where: ";{}\r\n\0".contains) else { throw ClientError.invalidPath }
            return "jdbc:sqlserver://\(host)" + (db.isEmpty ? "" : ";databaseName=\(session.database)")
        case .oracle:
            if session.oracleServiceType == "2" { return "jdbc:oracle:thin:@127.0.0.1:\(port):\(db)" }
            return "jdbc:oracle:thin:@//\(host)/\(db)"
        }
    }

    private static func managedURL(_ url: String, kind: DatabaseKind) -> Bool {
        let prefixes: [String]
        switch kind {
        case .mysql: prefixes = ["jdbc:mysql://127.0.0.1:"]
        case .postgresql: prefixes = ["jdbc:postgresql://127.0.0.1:"]
        case .gaussDB: prefixes = ["jdbc:gaussdb://127.0.0.1:"]
        case .dm: prefixes = ["jdbc:dm://127.0.0.1:"]
        case .db2: prefixes = ["jdbc:db2://127.0.0.1:"]
        case .sqlServer: prefixes = ["jdbc:sqlserver://127.0.0.1:"]
        case .oracle: prefixes = ["jdbc:oracle:thin:@//127.0.0.1:", "jdbc:oracle:thin:@127.0.0.1:"]
        }
        return prefixes.contains(where: url.hasPrefix)
    }
}
