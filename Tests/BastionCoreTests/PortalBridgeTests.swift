import CryptoKit
import Foundation
import Testing
@testable import BastionCore

private final class BridgeCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.withLock { values.append(value) } }
    func read() -> [String] { lock.withLock { values } }
}

@Test("Real encrypted loopback bridge enforces origin, authenticated encryption and CORS")
func encryptedPortalBridge() async throws {
    let capture = BridgeCapture()
    let deliveries = BridgeCapture()
    let bridge = try PortalBridge(deliveryHandler: { deliveries.append($0.kind) }) { capture.append($0) }
    defer { bridge.stop() }
    let configuration = try await bridge.start()
    let endpoint = try #require(URL(string: "http://127.0.0.1:\(configuration.port)/v1/sso"))
    func request(_ method: String, origin: String, body: Data? = nil) async throws -> HTTPURLResponse {
        var request = URLRequest(url: endpoint, timeoutInterval: 3)
        request.httpMethod = method
        request.setValue(origin, forHTTPHeaderField: "Origin")
        if method == "OPTIONS" {
            request.setValue("POST", forHTTPHeaderField: "Access-Control-Request-Method")
            request.setValue("content-type", forHTTPHeaderField: "Access-Control-Request-Headers")
        }
        if let body { request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.httpBody = body }
        let (_, response) = try await URLSession.shared.data(for: request)
        return try #require(response as? HTTPURLResponse)
    }
    let denied = try await request("OPTIONS", origin: "https://example.com")
    #expect(denied.statusCode == 403)
    #expect(denied.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == nil)
    let options = try await request("OPTIONS", origin: PortalBridge.origin)
    #expect(options.statusCode == 204)
    #expect(options.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == PortalBridge.origin)

    let client = P256.KeyAgreement.PrivateKey()
    let publicBytes = try #require(Data(base64Encoded: configuration.publicKey))
    let publicKey = try P256.KeyAgreement.PublicKey(x963Representation: publicBytes)
    let shared = try client.sharedSecretFromKeyAgreement(with: publicKey)
    let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(repeating: 0, count: 32),
        sharedInfo: PortalBridge.context, outputByteCount: 32)
    let uri = "ssosecdb://OFFLINE-NONLIVE"
    let sealed = try AES.GCM.seal(Data(uri.utf8), using: key, authenticating: PortalBridge.context)
    var bytes = try #require(sealed.combined)
    func envelope() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["publicKey": client.publicKey.x963Representation.base64EncodedString(),
                                                    "sealedBox": bytes.base64EncodedString()])
    }
    let accepted = try await request("POST", origin: PortalBridge.origin, body: envelope())
    #expect(accepted.statusCode == 202)
    #expect(capture.read() == [uri])
    let catalog = Data(#"{"kind":"mysql-catalog","resources":[{"id":1,"accountID":2,"name":"OFFLINE","accountName":"root","host":"192.0.2.1","port":3306}]}"#.utf8)
    bytes = try #require(AES.GCM.seal(catalog, using: key, authenticating: PortalBridge.context).combined)
    #expect(try await request("POST", origin: PortalBridge.origin, body: envelope()).statusCode == 202)
    #expect(deliveries.read() == ["mysql-catalog"])
    bytes[bytes.count - 1] ^= 1
    let damaged = try await request("POST", origin: PortalBridge.origin, body: envelope())
    #expect(damaged.statusCode == 400)
    #expect(capture.read() == [uri])
}
