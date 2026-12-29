import CryptoKit
import Foundation

public enum TOTPError: Error { case invalidConfiguration }

public struct TOTP: Sendable {
    public enum Algorithm: String, Sendable { case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512" }
    public let algorithm: Algorithm
    public let digits: Int
    public let period: Int
    private let key: Data

    public init(_ input: String) throws {
        guard input.utf8.count <= 4096 else { throw TOTPError.invalidConfiguration }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var secret = trimmed
        var algorithm: Algorithm = .sha1
        var digits = 6, period = 30
        if trimmed.lowercased().hasPrefix("otpauth://") {
            guard let url = URLComponents(string: trimmed), url.scheme?.lowercased() == "otpauth",
                  url.host?.lowercased() == "totp", url.user == nil, url.password == nil, url.port == nil,
                  url.fragment == nil else { throw TOTPError.invalidConfiguration }
            var parameters: [String: String] = [:]
            for item in url.queryItems ?? [] {
                let name = item.name.lowercased()
                guard parameters[name] == nil, let value = item.value else { throw TOTPError.invalidConfiguration }
                parameters[name] = value
            }
            guard let value = parameters["secret"] else { throw TOTPError.invalidConfiguration }
            secret = value
            if let value = parameters["algorithm"] {
                guard let parsed = Algorithm(rawValue: value.uppercased()) else { throw TOTPError.invalidConfiguration }
                algorithm = parsed
            }
            if let value = parameters["digits"] {
                guard let parsed = Int(value) else { throw TOTPError.invalidConfiguration }
                digits = parsed
            }
            if let value = parameters["period"] {
                guard let parsed = Int(value) else { throw TOTPError.invalidConfiguration }
                period = parsed
            }
        }
        guard (6...8).contains(digits), (15...120).contains(period) else { throw TOTPError.invalidConfiguration }
        key = try Self.base32(secret)
        self.algorithm = algorithm
        self.digits = digits
        self.period = period
    }

    public func code(at date: Date = Date()) throws -> String {
        let timestamp = date.timeIntervalSince1970
        guard timestamp.isFinite, timestamp >= 0, timestamp < Double(Int64.max) else { throw TOTPError.invalidConfiguration }
        var counter = (UInt64(timestamp) / UInt64(period)).bigEndian
        let message = withUnsafeBytes(of: &counter) { Data($0) }
        let symmetric = SymmetricKey(data: key)
        let mac: [UInt8]
        switch algorithm {
        case .sha1: mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: symmetric))
        case .sha256: mac = Array(HMAC<SHA256>.authenticationCode(for: message, using: symmetric))
        case .sha512: mac = Array(HMAC<SHA512>.authenticationCode(for: message, using: symmetric))
        }
        let offset = Int(mac.last! & 15)
        let number = mac[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } & 0x7fff_ffff
        let modulus = (0..<digits).reduce(UInt32(1)) { value, _ in value * 10 }
        return String(format: "%0*u", digits, number % modulus)
    }

    public func secondsRemaining(at date: Date = Date()) -> Int {
        let timestamp = date.timeIntervalSince1970
        guard timestamp.isFinite, timestamp >= 0 else { return 0 }
        return period - Int(timestamp.truncatingRemainder(dividingBy: Double(period)))
    }

    private static func base32(_ input: String) throws -> Data {
        var text = input.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        let paddedCount = text.count
        while text.hasSuffix("=") { text.removeLast() }
        let remainder = text.count % 8
        guard text.count <= 256, [0, 2, 4, 5, 7].contains(remainder),
              paddedCount == text.count || (paddedCount % 8 == 0 && paddedCount - text.count < 8) else {
            throw TOTPError.invalidConfiguration
        }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var accumulator: UInt32 = 0, bits = 0
        var result = Data()
        for character in text.utf8 {
            guard let value = alphabet.firstIndex(of: character) else { throw TOTPError.invalidConfiguration }
            accumulator = (accumulator << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                result.append(UInt8((accumulator >> bits) & 255))
                accumulator &= (1 << bits) - 1
            }
        }
        guard result.count >= 10, accumulator == 0 else { throw TOTPError.invalidConfiguration }
        return result
    }
}
