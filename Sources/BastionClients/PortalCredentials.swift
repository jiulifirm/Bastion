import BastionCore
import Foundation
import Security

public enum PortalLoginError: Error, Equatable {
    case invalidCredentials, missingUsername, missingPassword, missingToken
    case keychain(Int32), unavailable, rateLimited, helperMissing, scriptMissing, helperResponseMissing
}

public struct PortalLoginProfile: Codable, Sendable {
    public let username: String
    public let password: String
    public let otpInput: String?
    public let phoneToken: Bool

    public init(username: String, password: String, otpInput: String?, phoneToken: Bool) throws {
        guard !username.isEmpty else { throw PortalLoginError.missingUsername }
        guard !password.isEmpty else { throw PortalLoginError.missingPassword }
        guard !phoneToken || !(otpInput ?? "").isEmpty else { throw PortalLoginError.missingToken }
        guard username.utf8.count <= 256,
              !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              password.utf8.count <= 4096, !password.contains("\0") else {
            throw PortalLoginError.invalidCredentials
        }
        if let otpInput, !otpInput.isEmpty { _ = try TOTP(otpInput) }
        self.username = username
        self.password = password
        self.otpInput = otpInput
        self.phoneToken = phoneToken
    }

    public func handoff(at date: Date = Date()) throws -> Data {
        var result: [String: Any] = ["username": username, "password": password, "requiresTotp": phoneToken]
        if phoneToken, let otpInput {
            let token = try TOTP(otpInput)
            result["totp"] = try token.code(at: date)
            result["expiresAt"] = (floor(date.timeIntervalSince1970 / Double(token.period)) + 1) * Double(token.period)
        }
        return try JSONSerialization.data(withJSONObject: result)
    }

    public func retryDelay(since lastAttempt: Date?, at date: Date = Date()) throws -> Int {
        guard let lastAttempt else { return 0 }
        let cooldown = phoneToken ? try TOTP(otpInput ?? "").period : 30
        // A clock correction must not extend the wait beyond one complete interval.
        let elapsed = max(0, date.timeIntervalSince(lastAttempt))
        return Int(ceil(max(0, Double(cooldown) - elapsed)))
    }
}

public enum PortalCredentialStore {
    private static func query(for gateway: GatewayPolicy) -> [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.github.jiulifirm.bastion.portal",
        kSecAttrAccount as String: gateway.host,
        kSecAttrSynchronizable as String: false,
    ] }

    public static func load(for gateway: GatewayPolicy = .current) throws -> PortalLoginProfile? {
        var request = query(for: gateway)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw PortalLoginError.keychain(status) }
        guard var data = result as? Data else { throw PortalLoginError.invalidCredentials }
        defer { data.resetBytes(in: 0..<data.count) }
        guard let saved = try? JSONDecoder().decode(PortalLoginProfile.self, from: data) else {
            throw PortalLoginError.invalidCredentials
        }
        return try PortalLoginProfile(username: saved.username, password: saved.password,
                                      otpInput: saved.otpInput, phoneToken: saved.phoneToken)
    }

    public static func save(_ profile: PortalLoginProfile, for gateway: GatewayPolicy = .current) throws {
        var data = try JSONEncoder().encode(profile)
        defer { data.resetBytes(in: 0..<data.count) }
        let update = [kSecValueData as String: data] as CFDictionary
        let query = query(for: gateway)
        var status = SecItemUpdate(query as CFDictionary, update)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            item[kSecAttrLabel as String] = "Bastion 堡垒机登录"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PortalLoginError.keychain(status) }
    }
}
