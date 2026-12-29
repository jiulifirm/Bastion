import CryptoKit
import Foundation
import Security

public struct GatewayPolicy: Sendable {
    public let host: String
    public let certificateSHA256: Data

    public init(host: String, certificateSHA256Hex: String) throws {
        guard !host.isEmpty, !host.contains(where: "/\\@?#\r\n\0".contains),
              certificateSHA256Hex.count == 64 else { throw BastionError.untrustedGateway }
        var bytes = Data()
        var index = certificateSHA256Hex.startIndex
        while index < certificateSHA256Hex.endIndex {
            let end = certificateSHA256Hex.index(index, offsetBy: 2)
            guard let byte = UInt8(certificateSHA256Hex[index..<end], radix: 16) else {
                throw BastionError.untrustedGateway
            }
            bytes.append(byte)
            index = end
        }
        self.host = host
        certificateSHA256 = bytes
    }

    public static let current = try! GatewayPolicy(
        host: "bastion.example.com",
        certificateSHA256Hex: "062D00F264DA9AAD2824B2C1CDA0D8F591B7D201FB41F0B617DD6964495E3551"
    )
    public static let privateCloud = try! GatewayPolicy(
        host: "bastion-internal.example.com",
        certificateSHA256Hex: "9FDEA1B9F8854259E2098470BE7CE19E9D14D572C60F544F14AFD2D3C34B71B6"
    )
    public static let supported = [current, privateCloud]

    public static func resolve(_ host: String) -> GatewayPolicy? {
        supported.first { $0.host == host }
    }

    public func settingKey(_ name: String) -> String {
        host == Self.current.host ? name : name + "." + host
    }
}

public final class PortalReporter: NSObject, URLSessionDelegate, URLSessionTaskDelegate, Sendable {
    private let policy: GatewayPolicy
    public init(policy: GatewayPolicy) { self.policy = policy }

    public func verifyGateway() async throws {
        guard let url = URL(string: "https://\(policy.host)/") else { throw BastionError.untrustedGateway }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpMethod = "HEAD"
        let client = makeClient()
        defer { client.invalidateAndCancel() }
        do {
            let (_, response) = try await client.data(for: request)
            guard response is HTTPURLResponse else { throw BastionError.certificateRejected }
        } catch let error as URLError {
            switch error.code {
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .secureConnectionFailed:
                throw BastionError.certificateRejected
            case .cancelled where !Task.isCancelled:
                // URLSession reports a cancelled server-trust challenge as a cancelled request.
                throw BastionError.certificateRejected
            default: throw BastionError.portalTransport(error.errorCode)
            }
        }
    }

    public func report(_ session: DatabaseSession) async throws {
        try await report(gateway: session.gateway, sessionID: session.sessionID)
    }

    public func report(gateway: String, sessionID: String) async throws {
        guard gateway.lowercased() == policy.host.lowercased(), !sessionID.isEmpty,
              sessionID.utf8.count <= 255,
              !sessionID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw BastionError.untrustedGateway
        }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = policy.host
        parts.path = "/3.0/authService/ssoToolReport"
        guard let url = parts.url else { throw BastionError.untrustedGateway }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://\(policy.host)", forHTTPHeaderField: "Referer")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["b": ["sessionId": sessionID], "c": [:]])
        let client = makeClient()
        defer { client.invalidateAndCancel() }
        do {
            let (data, response) = try await client.data(for: request)
            struct Report: Decodable { let code: Int }
            guard let response = response as? HTTPURLResponse else { throw BastionError.portalRejected }
            guard response.statusCode == 200 else { throw BastionError.portalHTTP(response.statusCode) }
            guard data.count <= 1_048_576,
                  let report = try? JSONDecoder().decode(Report.self, from: data) else { throw BastionError.portalRejected }
            guard report.code == 0 else { throw BastionError.portalBusiness(report.code) }
        } catch let error as BastionError { throw error }
        catch let error as URLError { throw BastionError.portalTransport(error.errorCode) }
        catch { throw BastionError.portalRejected }
    }

    private func makeClient() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForResource = 8
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    public func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host.lowercased() == policy.host.lowercased(),
              challenge.protectionSpace.port == 443,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)) == policy.certificateSHA256,
              Self.isCurrent(leaf) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    static func isCurrent(_ certificate: SecCertificate, now: Date = Date()) -> Bool {
        let keys = [kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter] as CFArray
        guard let values = SecCertificateCopyValues(certificate, keys, nil) as? [String: Any],
              let before = values[kSecOIDX509V1ValidityNotBefore as String] as? [String: Any],
              let after = values[kSecOIDX509V1ValidityNotAfter as String] as? [String: Any],
              let start = before[kSecPropertyKeyValue as String] as? TimeInterval,
              let end = after[kSecPropertyKeyValue as String] as? TimeInterval else { return false }
        return Date(timeIntervalSinceReferenceDate: start) <= now && now <= Date(timeIntervalSinceReferenceDate: end)
    }
}
