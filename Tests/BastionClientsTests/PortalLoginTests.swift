import BastionCore
import Darwin
import Foundation
import Testing
@testable import BastionClients

@Test("Portal status accepts extra metadata and ignores unrelated process output")
func portalStatusResponse() throws {
    let data = Data("Ego status\n{\"status\":\"logged-in\",\"submitted\":true}\n".utf8)
    #expect(try PortalLoginClient.outcome(from: data) == .loggedIn)
    #expect(try PortalLoginClient.outcome(from: Data("{\"status\":\"needs-login\"}\n".utf8)) == .needsLogin)
    #expect(throws: PortalLoginError.helperResponseMissing) {
        try PortalLoginClient.outcome(from: Data("No status was returned".utf8))
    }
}

@Test("Ego-style stderr status is captured only when explicitly requested")
func portalHelperStatusStream() async throws {
    let executable = URL(fileURLWithPath: "/bin/sh")
    let arguments = ["-c", "printf BASTION-NONSECRET-STATUS >&2"]
    let omitted = try await CommandRunner.run(executable, arguments: arguments, timeout: 3)
    #expect(omitted.isEmpty)
    let captured = try await CommandRunner.run(executable, arguments: arguments, timeout: 3, captureStandardError: true)
    #expect(captured == Data("BASTION-NONSECRET-STATUS".utf8))
}

@Test("Portal login passes a single OTP, never its seed, to the browser")
func portalLoginPayload() throws {
    let seed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
    let profile = try PortalLoginProfile(username: "OFFLINE-USER", password: "NONLIVE-PASSWORD", otpInput: seed, phoneToken: true)
    let data = try profile.handoff(at: Date(timeIntervalSince1970: 59))
    let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(payload["totp"] as? String == "287082")
    #expect(payload["expiresAt"] as? Double == 60)
    let fractional = try #require(JSONSerialization.jsonObject(with: profile.handoff(at: Date(timeIntervalSince1970: 59.9))) as? [String: Any])
    #expect(fractional["expiresAt"] as? Double == 60)
    #expect(payload["otpInput"] == nil)
    #expect(!String(decoding: data, as: UTF8.self).contains(seed))
    #expect(throws: PortalLoginError.missingToken) {
        try PortalLoginProfile(username: "OFFLINE", password: "NONLIVE", otpInput: nil, phoneToken: true)
    }
    #expect(throws: PortalLoginError.missingUsername) {
        try PortalLoginProfile(username: "", password: "NONLIVE", otpInput: nil, phoneToken: false)
    }
    #expect(throws: PortalLoginError.missingPassword) {
        try PortalLoginProfile(username: "OFFLINE", password: "", otpInput: nil, phoneToken: false)
    }
}

@Test("Login retry delay preserves the interval and resumes after it expires")
func portalLoginRetryDelay() throws {
    let profile = try PortalLoginProfile(username: "OFFLINE", password: "NONLIVE", otpInput: nil, phoneToken: false)
    let last = Date(timeIntervalSince1970: 1000)
    #expect(try profile.retryDelay(since: nil, at: last) == 0)
    #expect(try profile.retryDelay(since: last, at: last) == 30)
    #expect(try profile.retryDelay(since: last, at: last.addingTimeInterval(29.2)) == 1)
    #expect(try profile.retryDelay(since: last, at: last.addingTimeInterval(30)) == 0)
    #expect(try profile.retryDelay(since: last, at: last.addingTimeInterval(300)) == 0)
}

@Test("Login retry delay uses the configured token period and bounds a backward clock change")
func portalLoginRetryClock() throws {
    let profile = try PortalLoginProfile(username: "OFFLINE", password: "NONLIVE",
        otpInput: "otpauth://totp/OFFLINE?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&period=60", phoneToken: true)
    let last = Date(timeIntervalSince1970: 1000)
    #expect(try profile.retryDelay(since: last, at: last.addingTimeInterval(20)) == 40)
    #expect(try profile.retryDelay(since: last, at: last.addingTimeInterval(60)) == 0)
    #expect(try profile.retryDelay(since: last.addingTimeInterval(3600), at: last) == 60)
}

@Test("Portal login broker uses a private directory and a single real Unix connection")
func portalLoginSocket() async throws {
    let data = Data("OFFLINE-NONLIVE-PAYLOAD".utf8)
    let broker = try PortalLoginBroker { data }
    defer { broker.stop() }
    let directory = URL(fileURLWithPath: broker.socketPath).deletingLastPathComponent()
    let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    let received = try await Task.detached { try receiveLogin(broker.socketPath) }.value
    #expect(received == data)
    // Directory removal unlinks the socket before removing its parent directory.
    for _ in 0..<30 {
        if !FileManager.default.fileExists(atPath: directory.path) { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    #expect(throws: PortalLoginError.self) { try receiveLogin(broker.socketPath) }
}

private func receiveLogin(_ path: String) throws -> Data {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw PortalLoginError.unavailable }
    defer { Darwin.close(fd) }
    var address = sockaddr_un()
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8) + [0]
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw PortalLoginError.unavailable }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { throw PortalLoginError.unavailable }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var result = Data()
    while true {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.recv(fd, &buffer, buffer.count, 0)
        if count == 0 { return result }
        guard count > 0, result.count + count <= 16_384 else { throw PortalLoginError.unavailable }
        result.append(contentsOf: buffer.prefix(count))
    }
}
