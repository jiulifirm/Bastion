import BastionCore
import CryptoKit
import Foundation

public enum EgoExtension {
    public static let hostName = "io.github.jiulifirm.bastion"

    public static func origin(resources: URL) throws -> String {
        let file = resources.appendingPathComponent("ego-extension/manifest.json")
        guard let bytes = try? Data(contentsOf: file), bytes.count < 32_768,
              let manifest = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let key = manifest["key"] as? String, let publicKey = Data(base64Encoded: key) else {
            throw NativeBridgeError.unavailable
        }
        let alphabet = Array("abcdefghijklmnop")
        let id = SHA256.hash(data: publicKey).prefix(16).flatMap { [alphabet[Int($0 >> 4)], alphabet[Int($0 & 15)]] }
        return "chrome-extension://" + String(id) + "/"
    }
}
