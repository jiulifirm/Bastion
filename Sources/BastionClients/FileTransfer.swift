import BastionCore
import Foundation

public struct FileSession: Sendable {
    public enum Kind: Int, Sendable { case ftp = 4, sftp = 5 }
    public let kind: Kind
    public let gateway: String
    public let port: UInt16
    public let ticket: String

    public init(fields: [String: String], allowedGateway: String) throws {
        guard fields["action"] == "db", let type = fields["type"].flatMap(Int.init),
              let kind = Kind(rawValue: type) else { throw BastionError.unsupportedProtocol }
        guard let host = fields["yxzIp"], host.lowercased() == allowedGateway.lowercased(),
              !host.isEmpty, !host.contains(where: "/\\@?#\r\n\0".contains) else {
            throw BastionError.untrustedGateway
        }
        guard let ticket = fields["sessionId"], !ticket.isEmpty, ticket.utf8.count <= 255,
              !ticket.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let port = UInt16(fields["proxyPort"].flatMap { $0.isEmpty ? nil : $0 } ?? "2222"), port > 0,
              fields["webPort"] == nil || fields["webPort"] == "443" else { throw BastionError.invalidSession }
        self.kind = kind
        gateway = host
        self.port = port
        self.ticket = ticket
    }
}

public struct FileTransferClient: Sendable {
    let askpassExecutable: URL
    public init(askpassExecutable: URL) { self.askpassExecutable = askpassExecutable }

    public func list(_ session: FileSession, remotePath: String) async throws -> String {
        let path = try Self.safePath(remotePath)
        let data = try await execute(session, ftpOptions: ["--list-only"], ftpPath: path,
                                     sftpCommands: "ls -la \(Self.quote(path))\nbye\n")
        guard let text = String(data: data, encoding: .utf8) else { throw ClientError.invalidResponse }
        return text
    }

    public func download(_ session: FileSession, remotePath: String, to localURL: URL,
                         replaceExisting: Bool = false) async throws {
        let remote = try Self.safePath(remotePath)
        guard localURL.isFileURL else { throw ClientError.invalidPath }
        let temporary = localURL.deletingLastPathComponent().appendingPathComponent(".bastion-\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                            attributes: [.posixPermissions: 0o600]) else { throw ClientError.invalidPath }
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try await execute(session, ftpOptions: ["--output", temporary.path], ftpPath: remote,
                              sftpCommands: "get \(Self.quote(remote)) \(Self.quote(temporary.path))\nbye\n")
        if FileManager.default.fileExists(atPath: localURL.path), replaceExisting {
            _ = try FileManager.default.replaceItemAt(localURL, withItemAt: temporary)
        } else { try FileManager.default.moveItem(at: temporary, to: localURL) }
    }

    public func upload(_ session: FileSession, localURL: URL, remotePath: String) async throws {
        let remote = try Self.safePath(remotePath)
        guard localURL.isFileURL, FileManager.default.isReadableFile(atPath: localURL.path) else {
            throw ClientError.invalidPath
        }
        _ = try await execute(session, ftpOptions: ["--upload-file", localURL.path], ftpPath: remote,
                              sftpCommands: "put \(Self.quote(localURL.path)) \(Self.quote(remote))\nbye\n")
    }

    private func execute(_ session: FileSession, ftpOptions: [String], ftpPath: String,
                         sftpCommands: String) async throws -> Data {
        if session.kind == .ftp {
            let config = try Self.ftpConfig(session, path: ftpPath)
            return try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/curl"), arguments: [
                "--disable", "--config", "-", "--fail", "--silent", "--show-error",
                "--connect-timeout", "10", "--max-time", "120", "--proto", "=ftp",
            ] + ftpOptions, input: config, timeout: 125)
        }
        let broker = try AskpassBroker(secret: session.ticket, executable: askpassExecutable)
        defer { broker.stop() }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Bastion", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_ASKPASS"] = broker.helper.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment["BASTION_ASKPASS_SOCKET"] = broker.socketPath
        environment["DISPLAY"] = ":0"
        return try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/sftp"), arguments: [
            "-oBatchMode=no", "-oStrictHostKeyChecking=ask", "-oNumberOfPasswordPrompts=1",
            "-oPreferredAuthentications=password", "-oPubkeyAuthentication=no",
            "-oUserKnownHostsFile=\(support.appendingPathComponent("known_hosts").path)",
            "-P", String(session.port), "-b", "-", "#sso@\(session.gateway)",
        ], input: Data(sftpCommands.utf8), environment: environment, timeout: 180)
    }

    static func safePath(_ value: String) throws -> String {
        guard !value.isEmpty, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ClientError.invalidPath
        }
        return value.hasPrefix("-") ? "./" + value : value
    }

    static func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func ftpConfig(_ session: FileSession, path: String) throws -> Data {
        var components = URLComponents()
        components.scheme = "ftp"
        components.host = session.gateway
        components.port = Int(session.port)
        components.path = path.hasPrefix("/") ? path : "/" + path
        guard let url = components.url else { throw ClientError.invalidPath }
        return Data("url = \(quote(url.absoluteString))\nuser = \(quote("#sso:" + session.ticket))\n".utf8)
    }
}
