import Darwin
import Foundation
import Testing
@testable import BastionCore

private func sessionFields() -> [String: String] {
    ["action": "db", "type": "8", "yxzIp": "127.0.0.1", "sessionId": "ticket-123",
     "username": "tést", "password": "OFFLINE", "dbIp": "192.0.2.2", "dbPort": "3306", "dbname": "example"]
}

@Test("Only a private legacy MySQL ticket can take its missing destination from the selected resource")
func legacyMySQLDestination() throws {
    let gateway = GatewayPolicy.privateCloud.host
    var fields = sessionFields()
    fields["yxzIp"] = gateway
    fields["dbIp"] = nil
    fields["dbPort"] = nil
    let resource = MySQLResource(id: 1, accountID: 2, name: "OFFLINE", accountName: "tést", host: "192.0.2.2", port: 3306)
    #expect(throws: BastionError.invalidSession) {
        try DatabaseSession(fields: fields, allowedGateway: gateway)
    }
    let session = try DatabaseSession(fields: fields, allowedGateway: gateway, legacyMySQLResource: resource)
    #expect(resource.matches(session))
    var different = fields
    different["dbIp"] = "192.0.2.3"
    #expect(throws: BastionError.invalidSession) {
        try DatabaseSession(fields: different, allowedGateway: gateway, legacyMySQLResource: resource)
    }
    different = fields
    different["username"] = "other"
    #expect(throws: BastionError.invalidSession) {
        try DatabaseSession(fields: different, allowedGateway: gateway, legacyMySQLResource: resource)
    }
    different = fields
    different["yxzIp"] = GatewayPolicy.current.host
    #expect(throws: BastionError.invalidSession) {
        try DatabaseSession(fields: different, allowedGateway: GatewayPolicy.current.host, legacyMySQLResource: resource)
    }
}

private struct SocketFailure: Error, CustomStringConvertible {
    let description: String
    init(_ detail: String = "socket operation") { description = "\(detail); errno=\(errno)" }
}

private final class LocalServer: @unchecked Sendable {
    let fd: Int32
    let port: UInt16

    init() throws {
        let socketFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        fd = socketFD
        guard socketFD >= 0 else { throw SocketFailure() }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let addressSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socketFD, $0, addressSize) }
        }
        guard result == 0, listen(fd, 8) == 0 else { Darwin.close(fd); throw SocketFailure() }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &address, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &size) }
        }) == 0 else { Darwin.close(fd); throw SocketFailure() }
        port = UInt16(bigEndian: address.sin_port)
        try setTimeout(fd)
    }

    func accept() throws -> Int32 {
        let client = Darwin.accept(fd, nil, nil)
        guard client >= 0 else { throw SocketFailure() }
        try setTimeout(client)
        return client
    }

    deinit { Darwin.close(fd) }
}

private func setTimeout(_ fd: Int32) throws {
    var timeout = timeval(tv_sec: 4, tv_usec: 0)
    guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
          setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
        throw SocketFailure()
    }
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

private func connect(_ port: UInt16) throws -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    try setTimeout(fd)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let addressSize = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, addressSize) }
    }
    guard result == 0 else { Darwin.close(fd); throw SocketFailure() }
    return fd
}

private func receive(_ fd: Int32, count: Int) throws -> Data {
    var result = Data()
    while result.count < count {
        var buffer = [UInt8](repeating: 0, count: min(65_536, count - result.count))
        let read = Darwin.recv(fd, &buffer, buffer.count, 0)
        guard read > 0 else { throw SocketFailure("receive: needed \(count), got \(result.count), result \(read)") }
        result.append(contentsOf: buffer.prefix(read))
    }
    return result
}

private func send(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { bytes in
        var position = 0
        while position < data.count {
            let sent = Darwin.send(fd, bytes.baseAddress!.advanced(by: position), data.count - position, 0)
            guard sent > 0 else { throw SocketFailure("send: needed \(data.count), sent \(position)") }
            position += sent
        }
    }
}

@Test("Real TCP: fragmented acknowledgement, greeting, backpressure and half-close", .timeLimit(.minutes(1)))
func transfersOverRealSockets() async throws {
    let server = try LocalServer()
    let request = try DatabaseSession(fields: sessionFields(), allowedGateway: "127.0.0.1")
    let expected = Data([121, 97, 98, 10] + Array("ticket-123".utf8) + [5] + Array("tést".utf8))
    let payload = Data((0..<200_000).map { UInt8($0 % 251) })
    let upstream = Task.detached {
        let fd = try server.accept()
        defer { Darwin.close(fd) }
        #expect(try receive(fd, count: expected.count) == expected)
        try send(fd, Data("suc".utf8))
        usleep(10_000)
        try send(fd, Data("cessGREETING".utf8))
        #expect(try receive(fd, count: payload.count) == payload)
        var byte: UInt8 = 0
        #expect(Darwin.recv(fd, &byte, 1, 0) == 0)
        try send(fd, payload)
        _ = shutdown(fd, SHUT_WR)
    }
    let tunnel = BastionTunnel(session: request, upstreamHost: "127.0.0.1", upstreamPort: server.port)
    let port = try await tunnel.start()
    do {
        try await Task.detached {
            let fd = try connect(port)
            defer { Darwin.close(fd) }
            #expect(try receive(fd, count: 8) == Data("GREETING".utf8))
            try send(fd, payload)
            _ = shutdown(fd, SHUT_WR)
            #expect(try receive(fd, count: payload.count) == payload)
            var byte: UInt8 = 0
            #expect(Darwin.recv(fd, &byte, 1, 0) == 0)
        }.value
        try await upstream.value
        await tunnel.stop()
    } catch { await tunnel.stop(); throw error }
    #expect(await tunnel.connectionCount() == 0)
}

@Test("An idle half-closed relay releases both sockets without waiting for the client", .timeLimit(.minutes(1)))
func reapsIdleHalfClosedRelay() async throws {
    func onSocketWorker<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result(catching: operation))
            }
        }
    }

    let server = try LocalServer()
    let request = try DatabaseSession(fields: sessionFields(), allowedGateway: "127.0.0.1")
    let upstream = Task {
        try await onSocketWorker {
            let fd = try server.accept()
            defer { Darwin.close(fd) }
            #expect(try receive(fd, count: request.handshake.count) == request.handshake)
            try send(fd, Data("successGREETING".utf8))
            _ = shutdown(fd, SHUT_WR)
            var byte: UInt8 = 0
            #expect(Darwin.recv(fd, &byte, 1, 0) == 0)
        }
    }
    let tunnel = BastionTunnel(session: request, upstreamHost: "127.0.0.1", upstreamPort: server.port,
                               halfCloseIdleTimeout: 0.2)
    let port = try await tunnel.start()
    do {
        let client = try await onSocketWorker {
            let fd = try connect(port)
            do {
                #expect(try receive(fd, count: 8) == Data("GREETING".utf8))
                var byte: UInt8 = 0
                #expect(Darwin.recv(fd, &byte, 1, 0) == 0)
                return fd
            } catch { Darwin.close(fd); throw error }
        }
        defer { Darwin.close(client) }
        try await upstream.value
        for _ in 0..<50 {
            if await tunnel.connectionCount() == 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await tunnel.connectionCount() == 0)
        await tunnel.stop()
    } catch { await tunnel.stop(); throw error }
}

@Test("Rejected handshake cannot receive client authentication", .timeLimit(.minutes(1)))
func rejectsBeforeForwarding() async throws {
    let server = try LocalServer()
    let request = try DatabaseSession(fields: sessionFields(), allowedGateway: "127.0.0.1")
    let upstream = Task.detached {
        let fd = try server.accept()
        defer { Darwin.close(fd) }
        _ = try receive(fd, count: request.handshake.count)
        try send(fd, Data("denied!".utf8))
        var byte: UInt8 = 0
        #expect(Darwin.recv(fd, &byte, 1, 0) == 0)
    }
    let tunnel = BastionTunnel(session: request, upstreamHost: "127.0.0.1", upstreamPort: server.port)
    let port = try await tunnel.start()
    do {
        try await Task.detached {
            let fd = try connect(port)
            defer { Darwin.close(fd) }
            try send(fd, Data("CLIENT-AUTH-MUST-NOT-LEAK".utf8))
            var byte: UInt8 = 0
            let result = Darwin.recv(fd, &byte, 1, 0)
            #expect(result == 0 || (result == -1 && errno == ECONNRESET))
        }.value
        try await upstream.value
        await tunnel.stop()
    } catch { await tunnel.stop(); throw error }
    #expect(await tunnel.connectionCount() == 0)
}

@Test("Destination and handshake length validation")
func rejectsUntrustedRequests() throws {
    var fields = sessionFields()
    fields["yxzIp"] = "example.invalid"
    #expect(throws: BastionError.untrustedGateway) {
        try DatabaseSession(fields: fields, allowedGateway: "127.0.0.1")
    }
    fields = sessionFields()
    fields["sessionId"] = String(repeating: "é", count: 128)
    #expect(throws: BastionError.invalidSession) {
        try DatabaseSession(fields: fields, allowedGateway: "127.0.0.1")
    }
    fields = sessionFields()
    fields["username"] = "user\nother"
    #expect(throws: BastionError.invalidSession) {
        try DatabaseSession(fields: fields, allowedGateway: "127.0.0.1")
    }
    #expect(DatabaseKind.allCases.map(\.gatewayPort) == [50000, 33306, 1433, 1521, 15432, 18000, 15236])
}

@Test("Stopping an active tunnel closes both peers", .timeLimit(.minutes(1)))
func stopsActiveConnections() async throws {
    let server = try LocalServer()
    let request = try DatabaseSession(fields: sessionFields(), allowedGateway: "127.0.0.1")
    let upstream = Task.detached {
        let fd = try server.accept()
        defer { Darwin.close(fd) }
        _ = try receive(fd, count: request.handshake.count)
        try send(fd, Data("success".utf8))
        #expect(try receive(fd, count: 4) == Data("PING".utf8))
        try send(fd, Data("ACK".utf8))
        var byte: UInt8 = 0
        #expect(Darwin.recv(fd, &byte, 1, 0) == 0)
    }
    let tunnel = BastionTunnel(session: request, upstreamHost: "127.0.0.1", upstreamPort: server.port)
    let port = try await tunnel.start()
    do {
        let client = try await Task.detached {
            let fd = try connect(port)
            try send(fd, Data("PING".utf8))
            #expect(try receive(fd, count: 3) == Data("ACK".utf8))
            return fd
        }.value
        defer { Darwin.close(client) }
        await tunnel.stop()
        try await upstream.value
        #expect(await tunnel.connectionCount() == 0)
        var byte: UInt8 = 0
        #expect(Darwin.recv(client, &byte, 1, 0) == 0)
    } catch { await tunnel.stop(); throw error }
}

@Test("Fixed listener renews tickets for new connections without interrupting an existing client", .timeLimit(.minutes(1)))
func replacesTicketAtFixedPort() async throws {
    let server = try LocalServer()
    let old = try DatabaseSession(fields: sessionFields(), allowedGateway: "127.0.0.1")
    var fields = sessionFields()
    fields["sessionId"] = "fresh-ticket"
    let fresh = try DatabaseSession(fields: fields, allowedGateway: "127.0.0.1")
    let upstream = Task.detached {
        let first = try server.accept()
        defer { Darwin.close(first) }
        #expect(try receive(first, count: old.handshake.count) == old.handshake)
        try send(first, Data("successOLD".utf8))
        let second = try server.accept()
        defer { Darwin.close(second) }
        #expect(try receive(second, count: fresh.handshake.count) == fresh.handshake)
        try send(second, Data("successNEW".utf8))
        #expect(try receive(first, count: 4) == Data("PING".utf8))
        try send(first, Data("PONG".utf8))
    }
    let tunnel = BastionTunnel(session: old, upstreamHost: "127.0.0.1", upstreamPort: server.port)
    let port = try await tunnel.start()
    do {
        let client = try await Task.detached {
            let fd = try connect(port)
            #expect(try receive(fd, count: 3) == Data("OLD".utf8))
            return fd
        }.value
        defer { Darwin.close(client) }
        try await tunnel.replaceSession(fresh)
        try await Task.detached {
            let next = try connect(port)
            defer { Darwin.close(next) }
            #expect(try receive(next, count: 3) == Data("NEW".utf8))
            try send(client, Data("PING".utf8))
            #expect(try receive(client, count: 4) == Data("PONG".utf8))
        }.value
        try await upstream.value
        var wrongFields = fields
        wrongFields["dbIp"] = "192.0.2.99"
        let wrong = try DatabaseSession(fields: wrongFields, allowedGateway: "127.0.0.1")
        await #expect(throws: BastionError.invalidSession) { try await tunnel.replaceSession(wrong) }
        let collision = BastionTunnel(session: old, upstreamHost: "127.0.0.1", upstreamPort: server.port)
        await #expect(throws: FixedPortError.occupied(port)) { try await collision.start(localPort: port) }
        await tunnel.stop()
        let restarted = BastionTunnel(session: fresh, upstreamHost: "127.0.0.1", upstreamPort: server.port)
        #expect(try await restarted.start(localPort: port) == port)
        await restarted.stop()
    } catch { await tunnel.stop(); throw error }
}

@Test("MySQL readiness checks validate the greeting and report server error codes without sending authentication", .timeLimit(.minutes(1)))
func validatesMySQLGreeting() async throws {
    for marker in [UInt8(10), UInt8(255)] {
        let server = try LocalServer()
        let worker = Task.detached {
            let fd = try server.accept()
            defer { Darwin.close(fd) }
            let body = marker == 10 ? Data([10] + Array("8.0.OFFLINE".utf8) + [0]) : Data([255, 16, 4])
            let header = Data([UInt8(body.count), 0, 0, 0])
            try send(fd, header + body)
            var byte: UInt8 = 0
            #expect(Darwin.recv(fd, &byte, 1, 0) == 0)
        }
        if marker == 10 { #expect(try await MySQLProbe.check(localPort: server.port) == "8.0.OFFLINE") }
        else { await #expect(throws: MySQLProbeError.server(1040)) { try await MySQLProbe.check(localPort: server.port) } }
        try await worker.value
    }
}
