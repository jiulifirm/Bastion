import BastionCore
import Foundation

public enum PortalLoginOutcome { case loggedIn, ready, needsLogin, partial, needsInteraction }

public enum PortalLoginClient {
    public static func login(profile: PortalLoginProfile, script: URL, transport: PortalBridge.Configuration,
                             connectMySQL: Bool = true) async throws -> PortalLoginOutcome {
        let broker = try PortalLoginBroker {
            if profile.phoneToken, let input = profile.otpInput {
                let token = try TOTP(input)
                let remaining = token.secondsRemaining()
                if remaining <= 5 { Thread.sleep(forTimeInterval: Double(remaining) + 0.1) }
            }
            return try profile.handoff()
        }
        defer { broker.stop() }
        return try await execute(script: script, function: "run", arguments: [broker.socketPath, profile.phoneToken, try configuration(transport), connectMySQL])
    }

    public static func open(script: URL, transport: PortalBridge.Configuration) async throws -> PortalLoginOutcome {
        try await execute(script: script, function: "openPortal", arguments: [try configuration(transport)])
    }

    private static func configuration(_ value: PortalBridge.Configuration) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private static func execute(script: URL, function: String, arguments: [Any]) async throws -> PortalLoginOutcome {
        let launcher = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/ego-browser")
        guard FileManager.default.isExecutableFile(atPath: launcher.path) else { throw PortalLoginError.helperMissing }
        guard FileManager.default.fileExists(atPath: script.path) else { throw PortalLoginError.scriptMissing }
        let values: [Any] = [script.absoluteString, arguments]
        let encoded = try JSONSerialization.data(withJSONObject: values)
        guard let parameters = String(data: encoded, encoding: .utf8) else { throw PortalLoginError.unavailable }
        let source = "const [url,args]=\(parameters); try { const module=await import(url); console.log(JSON.stringify(await module.\(function)(...args))); } catch { console.log(JSON.stringify({status:'needs-interaction'})); }"
        // Ego's embedded Node output (including console.log) is carried on stderr.
        let result = try await CommandRunner.run(launcher, arguments: ["nodejs", "-e", source], timeout: 180,
                                                 captureStandardError: true)
        return try outcome(from: result)
    }

    static func outcome(from result: Data) throws -> PortalLoginOutcome {
        struct Response: Decodable { let status: String }
        let lines = String(decoding: result, as: UTF8.self).split(separator: "\n").reversed()
        for line in lines {
            guard let response = try? JSONDecoder().decode(Response.self, from: Data(line.utf8)) else { continue }
            switch response.status {
            case "logged-in": return .loggedIn
            case "ready": return .ready
            case "needs-login": return .needsLogin
            case "partial": return .partial
            default: return .needsInteraction
            }
        }
        throw PortalLoginError.helperResponseMissing
    }
}
