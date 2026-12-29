import Foundation
import Testing
@testable import BastionCore

@Test("Opt-in live HTTPS: fixed gateway leaf certificate", .enabled(if: ProcessInfo.processInfo.environment["BASTION_LIVE_GATEWAY"] == "1"))
func liveGatewayCertificate() async throws {
    let policy = GatewayPolicy.current
    let reporter = PortalReporter(policy: policy)
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = 10
    let client = URLSession(configuration: config, delegate: reporter, delegateQueue: nil)
    defer { client.invalidateAndCancel() }
    let (data, response) = try await client.data(from: #require(URL(string: "https://\(policy.host)/")))
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(String(data: data.prefix(100), encoding: .utf8)?.lowercased().contains("html") == true)
}

@Test("Opt-in live HTTPS: private gateway accepts only its pinned leaf", .enabled(if: ProcessInfo.processInfo.environment["BASTION_LIVE_PRIVATE_GATEWAY"] == "1"))
func livePrivateGatewayCertificate() async throws {
    let privatePolicy = GatewayPolicy.privateCloud
    try await PortalReporter(policy: privatePolicy).verifyGateway()

    let wrongPin = try GatewayPolicy(host: privatePolicy.host,
        certificateSHA256Hex: String(repeating: "0", count: 64))
    await #expect(throws: BastionError.certificateRejected) {
        try await PortalReporter(policy: wrongPin).verifyGateway()
    }
}
