import CryptoKit
import Foundation
import Security
import Testing
@testable import BastionCore

@Test("Pinned public certificate dates use Security's reference-time representation")
func pinnedCertificateDates() throws {
    let url = try #require(Bundle.module.url(forResource: "portal-public", withExtension: "pem"))
    let pem = try String(contentsOf: url, encoding: .utf8)
    let encoded = pem.split(separator: "\n").filter { !$0.hasPrefix("---") }.joined()
    let bytes = try #require(Data(base64Encoded: encoded))
    let certificate = try #require(SecCertificateCreateWithData(nil, bytes as CFData))
    #expect(Data(SHA256.hash(data: bytes)) == GatewayPolicy.current.certificateSHA256)
    #expect(PortalReporter.isCurrent(certificate, now: Date(timeIntervalSince1970: 1_793_145_600)))
    #expect(!PortalReporter.isCurrent(certificate, now: Date(timeIntervalSince1970: 0)))
    #expect(!PortalReporter.isCurrent(certificate, now: Date(timeIntervalSince1970: 4_000_000_000)))
}
