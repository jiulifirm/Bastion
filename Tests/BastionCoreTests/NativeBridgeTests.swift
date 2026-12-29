import Darwin
import Foundation
import Testing
@testable import BastionCore

private let testExtensionOrigin = "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/"
private final class NativeCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.lock(); defer { lock.unlock() }; count += 1 }
    func read() -> Int { lock.lock(); defer { lock.unlock() }; return count }
}
private func testSocket() throws -> String {
    let directory = URL(fileURLWithPath: "/tmp/bastion-native-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return directory.appendingPathComponent("s").path
}
private func packet(_ fd: Int32, where predicate: ([String: Any]) -> Bool = { _ in true }) throws -> [String: Any] {
    for _ in 0..<20 {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
        guard poll(&descriptor, 1, 5000) > 0, let bytes = try NativeMessageIO.read(from: fd) else { throw NativeBridgeError.timedOut }
        let value = try NativeMessageIO.object(bytes)
        if predicate(value) { return value }
    }
    throw NativeBridgeError.invalidMessage
}
private func sendPacket(_ fd: Int32, _ value: [String: Any]) throws { try NativeMessageIO.write(NativeMessageIO.encode(value), to: fd) }
private func nextPacket(_ fd: Int32, available: Bool? = nil) async throws -> Data {
    try await Task.detached {
        try NativeMessageIO.encode(packet(fd, where: { available == nil || $0["available"] as? Bool == available }))
    }.value
}

@Test("Native message framing handles UTF-8 and rejects truncation or oversized messages")
func nativeFrames() throws {
    var descriptors: [Int32] = [0, 0]
    #expect(Darwin.pipe(&descriptors) == 0)
    defer { Darwin.close(descriptors[0]); Darwin.close(descriptors[1]) }
    let body = try NativeMessageIO.encode(["message": "离线校验"])
    try NativeMessageIO.write(body, to: descriptors[1])
    #expect(try NativeMessageIO.read(from: descriptors[0]) == body)
    var tooLarge = UInt32(NativeMessageIO.maximumLength + 1).littleEndian
    _ = withUnsafeBytes(of: &tooLarge) { Darwin.write(descriptors[1], $0.baseAddress, 4) }
    #expect(throws: NativeBridgeError.invalidMessage) { try NativeMessageIO.read(from: descriptors[0]) }
    #expect(throws: NativeBridgeError.invalidMessage) { try NativeMessageIO.encode(["value": String(repeating: "x", count: NativeMessageIO.maximumLength)]) }
    var partial: [Int32] = [0, 0]
    #expect(Darwin.pipe(&partial) == 0)
    defer { Darwin.close(partial[0]) }
    let header = Data([12, 0, 0, 0, 123])
    header.withUnsafeBytes { _ = Darwin.write(partial[1], $0.baseAddress, header.count) }
    Darwin.close(partial[1])
    #expect(throws: NativeBridgeError.disconnected) { try NativeMessageIO.read(from: partial[0]) }
}

@Test("A peer that fails process identity validation receives no app state", .timeLimit(.minutes(1)))
func rejectsUntrustedNativeProcess() throws {
    let path = try testSocket(), checked = NativeCapture()
    defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path) }
    let server = try NativeBridgeServer(path: path, origin: testExtensionOrigin, peerValidator: { pid in
        if pid == getpid() { checked.add() }; return false
    }, connection: { _ in }, delivery: { _ in })
    defer { server.stop() }
    let fd = try NativeSocket.connect(path)
    defer { Darwin.close(fd) }
    do { try sendPacket(fd, ["type": "hello", "origin": testExtensionOrigin]) } catch NativeBridgeError.disconnected { }
    #expect(try NativeMessageIO.read(from: fd) == nil)
    #expect(checked.read() == 1)
    #expect(!NativeCodeIdentity.matchesCurrentExecutable(-1))
    #expect(!NativeCodeIdentity.isEgoParent())
}

@Test("Native app socket restricts ownership, origin and delivery payloads", .timeLimit(.minutes(1)))
func nativeSocketSecurity() async throws {
    let path = try testSocket()
    defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path) }
    let capture = NativeCapture()
    let server = try NativeBridgeServer(path: path, origin: testExtensionOrigin, peerValidator: { _ in true }, connection: { _ in }, delivery: { _ in capture.add() })
    defer { server.stop() }
    var info = stat()
    #expect(lstat(path, &info) == 0)
    #expect(info.st_uid == getuid())
    #expect(info.st_mode & 0o777 == 0o600)
    let wrong = try NativeSocket.connect(path)
    try sendPacket(wrong, ["type": "hello", "origin": "chrome-extension://bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/"])
    #expect(try NativeMessageIO.read(from: wrong) == nil)
    Darwin.close(wrong)
    let fd = try NativeSocket.connect(path)
    defer { Darwin.close(fd) }
    try sendPacket(fd, ["type": "hello", "origin": testExtensionOrigin])
    #expect(try packet(fd)["available"] as? Bool == true)
    let invalidID = UUID().uuidString
    try sendPacket(fd, ["type": "delivery", "id": invalidID, "payload": "https://example.com"])
    #expect(try packet(fd)["ok"] as? Bool == false)
    #expect(capture.read() == 0)
    let catalog = #"{"kind":"mysql-catalog","resources":[{"id":1,"accountID":2,"name":"OFFLINE","accountName":"root","host":"192.0.2.1","port":3306}]}"#
    let deliveryID = UUID().uuidString
    try sendPacket(fd, ["type": "delivery", "id": deliveryID, "payload": catalog])
    #expect(try packet(fd)["ok"] as? Bool == true)
    #expect(capture.read() == 1)
    try sendPacket(fd, ["type": "delivery", "id": deliveryID, "payload": catalog])
    #expect(try packet(fd)["ok"] as? Bool == true)
    #expect(capture.read() == 1)
    let encryptedSession = #"{"kind":"mysql-session","resource":{"id":1,"accountID":2,"name":"OFFLINE","accountName":"root","host":"192.0.2.1","port":3306},"encryptedDB":"OFFLINE-ENCRYPTED-PAYLOAD-FIXTURE"}"#
    try sendPacket(fd, ["type": "delivery", "id": UUID().uuidString, "payload": encryptedSession])
    #expect(try packet(fd)["ok"] as? Bool == false)
    #expect(capture.read() == 1)
    try sendPacket(fd, ["type": "delivery", "id": UUID().uuidString, "payload": encryptedSession, "gateway": GatewayPolicy.privateCloud.host])
    #expect(try packet(fd)["ok"] as? Bool == true)
    #expect(capture.read() == 2)
    #expect(throws: NativeBridgeError.occupied) {
        try NativeBridgeServer(path: path, origin: testExtensionOrigin, peerValidator: { _ in true }, connection: { _ in }, delivery: { _ in })
    }
    let seed = Data(#"{"username":"OFFLINE","password":"NONLIVE","otpInput":"SECRET-SEED"}"#.utf8)
    await #expect(throws: NativeBridgeError.invalidMessage) { try await server.execute(action: "login", login: seed) }
}

@Test("Native commands return once and disconnects never replay a login", .timeLimit(.minutes(1)))
func nativeCommandLifecycle() async throws {
    let path = try testSocket()
    defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path) }
    let server = try NativeBridgeServer(path: path, origin: testExtensionOrigin, peerValidator: { _ in true }, connection: { _ in }, delivery: { _ in })
    defer { server.stop() }
    let fd = try NativeSocket.connect(path)
    try sendPacket(fd, ["type": "hello", "origin": testExtensionOrigin])
    _ = try packet(fd)
    let login = Data(#"{"username":"OFFLINE","password":"NONLIVE","requiresTotp":true,"totp":"123456","expiresAt":9999999999}"#.utf8)
    let first = Task { try await server.execute(action: "login", login: login, connectMySQL: false, foreground: true) }
    let command = try NativeMessageIO.object(await nextPacket(fd))
    #expect(command["action"] as? String == "login")
    #expect(command["connectMySQL"] as? Bool == false)
    #expect(command["foreground"] as? Bool == true)
    #expect(!(command["login"] as? String ?? "").contains("otpInput"))
    await #expect(throws: NativeBridgeError.busy) { try await server.execute(action: "prepare") }
    let id = try #require(command["id"] as? String)
    try sendPacket(fd, ["type": "result", "id": id, "outcome": "logged-in"])
    #expect(try await first.value == "logged-in")
    let second = Task { try await server.execute(action: "login", login: login) }
    _ = try await nextPacket(fd)
    Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd)
    await #expect(throws: NativeBridgeError.disconnected) { try await second.value }
    let next = try NativeSocket.connect(path)
    defer { Darwin.close(next) }
    try sendPacket(next, ["type": "hello", "origin": testExtensionOrigin])
    _ = try packet(next)
    var check = pollfd(fd: next, events: Int16(POLLIN), revents: 0)
    #expect(poll(&check, 1, 200) == 0)
}

@Test("Private login credentials require an instance-aware reply from the connected extension", .timeLimit(.minutes(1)))
func privateGatewayCommand() async throws {
    let path = try testSocket()
    defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path) }
    let server = try NativeBridgeServer(path: path, origin: testExtensionOrigin, peerValidator: { _ in true },
        connection: { _ in }, delivery: { _ in })
    defer { server.stop() }
    let fd = try NativeSocket.connect(path)
    defer { Darwin.close(fd) }
    try sendPacket(fd, ["type": "hello", "origin": testExtensionOrigin])
    let gateway = GatewayPolicy.privateCloud.host
    #expect((try packet(fd)["gateways"] as? [String])?.contains(gateway) == true)
    let login = Data(#"{"username":"OFFLINE","password":"NONLIVE","requiresTotp":false}"#.utf8)
    await #expect(throws: NativeBridgeError.unavailable) {
        try await server.execute(action: "login", login: login, gateway: gateway)
    }
    let legacy = Task { try await server.execute(action: "prepare", gateway: gateway) }
    let first = try NativeMessageIO.object(await nextPacket(fd))
    #expect(first["gateway"] as? String == gateway)
    try sendPacket(fd, ["type": "result", "id": try #require(first["id"]), "outcome": "needs-login"])
    await #expect(throws: NativeBridgeError.invalidMessage) { try await legacy.value }
    let prepare = Task { try await server.execute(action: "prepare", gateway: gateway) }
    let second = try NativeMessageIO.object(await nextPacket(fd))
    try sendPacket(fd, ["type": "result", "id": try #require(second["id"]), "outcome": "needs-login", "gateway": gateway])
    #expect(try await prepare.value == "needs-login")
    let submit = Task { try await server.execute(action: "login", login: login, gateway: gateway) }
    let third = try NativeMessageIO.object(await nextPacket(fd))
    #expect(third["gateway"] as? String == gateway)
    #expect(third["login"] as? String == String(decoding: login, as: UTF8.self))
    try sendPacket(fd, ["type": "result", "id": try #require(third["id"]), "outcome": "logged-in", "gateway": gateway])
    #expect(try await submit.value == "logged-in")
}

@Test("A connected native host follows app socket replacement without launching the app", .timeLimit(.minutes(1)))
func nativeHostRestart() async throws {
    let path = try testSocket()
    defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path) }
    let launches = NativeCapture(), ended = NativeCapture()
    let server = try NativeBridgeServer(path: path, origin: testExtensionOrigin, peerValidator: { _ in true }, connection: { _ in }, delivery: { _ in })
    var input: [Int32] = [0, 0], output: [Int32] = [0, 0]
    #expect(Darwin.pipe(&input) == 0); #expect(Darwin.pipe(&output) == 0)
    let browserRead = output[0]
    defer { Darwin.close(input[0]); Darwin.close(output[0]); Darwin.close(output[1]) }
    let host = try NativeMessagingHost(path: path, origin: testExtensionOrigin, allowedOrigin: testExtensionOrigin,
        serverValidator: { _ in true },
        input: input[0], output: output[1], launch: { launches.add() }, ended: { ended.add() })
    try host.start()
    let original = try NativeMessageIO.object(await nextPacket(browserRead, available: true))
    server.stop()
    _ = try await nextPacket(browserRead, available: false)
    for _ in 0..<100 {
        if !FileManager.default.fileExists(atPath: path) { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    let replacement = try NativeBridgeServer(path: path, origin: testExtensionOrigin, peerValidator: { _ in true }, connection: { _ in }, delivery: { _ in })
    defer { replacement.stop() }
    let new = try NativeMessageIO.object(await nextPacket(browserRead, available: true))
    #expect(original["instance"] as? String != new["instance"] as? String)
    #expect(launches.read() == 0)
    Darwin.close(input[1])
    for _ in 0..<100 { if ended.read() > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
    #expect(ended.read() == 1)
    withExtendedLifetime(host) {}
}

@Test("A native host rejects a socket server with the wrong code identity", .timeLimit(.minutes(1)))
func nativeHostRejectsServerIdentity() async throws {
    let path = try testSocket()
    defer { try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path) }
    let server = try NativeBridgeServer(path: path, origin: testExtensionOrigin, peerValidator: { _ in true }, connection: { _ in }, delivery: { _ in })
    defer { server.stop() }
    var input: [Int32] = [0, 0], output: [Int32] = [0, 0]
    #expect(Darwin.pipe(&input) == 0); #expect(Darwin.pipe(&output) == 0)
    defer { for fd in input + output { Darwin.close(fd) } }
    let ended = NativeCapture(), checked = NativeCapture()
    let host = try NativeMessagingHost(path: path, origin: testExtensionOrigin, allowedOrigin: testExtensionOrigin,
        serverValidator: { pid in if pid == getpid() { checked.add() }; return false },
        input: input[0], output: output[1], launch: {}, ended: { ended.add() })
    try host.start()
    for _ in 0..<100 { if ended.read() > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
    #expect(checked.read() == 1)
    #expect(ended.read() == 1)
    var check = pollfd(fd: output[0], events: Int16(POLLIN), revents: 0)
    #expect(poll(&check, 1, 20) == 0)
    withExtendedLifetime(host) {}
}
