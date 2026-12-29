import CommonCrypto
import CoreFoundation
import Foundation

public enum SsoProtocolError: Error, Equatable, Sendable {
    case malformedEnvelope
    case decryptionFailed
}

public enum SsoEnvelope {
    // Fixed Windows-client compatibility constants; they do not authenticate a sender.
    private static let transportKey = "tmppasswordver1."
    private static let resourceKey = "sq(3BGvoltJiEu5!"

    /// Decodes an envelope in memory. Returned fields may contain credentials and session tickets.
    public static func decode(_ uri: String) throws -> [String: String] {
        let prefix = "ssosecdb://"
        guard uri.utf8.count <= 65_536, uri.hasPrefix(prefix) else {
            throw SsoProtocolError.malformedEnvelope
        }
        var payload = String(uri.dropFirst(prefix.count))
        if payload.hasSuffix("/") { payload.removeLast() }
        let outer = try parseFields(unwrap(payload, key: transportKey))
        guard let action = outer["action"], ["db", "rdp", "ad"].contains(action) else {
            throw SsoProtocolError.malformedEnvelope
        }
        if action == "ad" { return outer }
        guard let nested = outer[action] else {
            throw SsoProtocolError.malformedEnvelope
        }
        return try decodeResource(nested, action: action)
    }

    /// Decodes the inner database payload received from the authenticated legacy portal.
    public static func decodeDatabasePayload(_ payload: String) throws -> [String: String] {
        guard payload.utf8.count <= 65_536 else { throw SsoProtocolError.malformedEnvelope }
        return try decodeResource(payload, action: "db")
    }

    private static func decodeResource(_ payload: String, action: String) throws -> [String: String] {
        var fields = try parseFields(unwrap(payload, key: resourceKey))
        fields["action"] = fields["action"] ?? action
        return fields
    }

    private static func parseFields(_ text: String) throws -> [String: String] {
        guard let data = text.data(using: .utf8) else {
            throw SsoProtocolError.malformedEnvelope
        }
        do {
            guard let values = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw SsoProtocolError.malformedEnvelope
            }
            var fields: [String: String] = [:]
            // Newtonsoft's Dictionary<string,string> conversion also accepts scalar JSON values.
            for (key, value) in values {
                switch value {
                case let text as String: fields[key] = text
                case let number as NSNumber:
                    fields[key] = CFGetTypeID(number) == CFBooleanGetTypeID()
                        ? (number.boolValue ? "True" : "False") : number.stringValue
                case is NSNull: break
                default: throw SsoProtocolError.malformedEnvelope
                }
            }
            return fields
        } catch {
            // JSON errors can include fragments of the decrypted input.
            throw SsoProtocolError.malformedEnvelope
        }
    }

    private static func unwrap(_ text: String, key: String) throws -> String {
        let bytes = Array(text.utf8)
        guard bytes.count > 24, bytes.allSatisfy({ $0 < 128 }) else {
            throw SsoProtocolError.malformedEnvelope
        }
        let iv = Array(bytes[0..<8]) + Array(bytes[16..<24])
        let encoded = String(decoding: Array(bytes[8..<16]) + Array(bytes[24...]), as: UTF8.self)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        guard let input = Data(base64Encoded: encoded), !input.isEmpty,
              input.count % kCCBlockSizeAES128 == 0 else {
            throw SsoProtocolError.malformedEnvelope
        }
        let keyBytes = Array(key.utf8)
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        let capacity = output.count
        var count = 0
        let status = input.withUnsafeBytes { source in
            keyBytes.withUnsafeBytes { keyPointer in
                iv.withUnsafeBytes { ivPointer in
                    output.withUnsafeMutableBytes { destination in
                        CCCrypt(
                            CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyPointer.baseAddress, keyBytes.count, ivPointer.baseAddress,
                            source.baseAddress, input.count, destination.baseAddress, capacity, &count
                        )
                    }
                }
            }
        }
        defer {
            _ = output.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
        }
        guard status == kCCSuccess,
              let result = String(bytes: output.prefix(count), encoding: .utf8) else {
            throw SsoProtocolError.decryptionFailed
        }
        return result
    }
}
