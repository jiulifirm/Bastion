import Darwin
import Foundation

public enum MySQLProbeError: Error, Equatable { case unavailable, timedOut, invalidGreeting, server(Int) }

public enum MySQLProbe {
    /// Reads only the unauthenticated server greeting; sends no credentials or SQL.
    public static func check(localPort: UInt16) async throws -> String {
        try await Task.detached {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw MySQLProbeError.unavailable }
            defer { Darwin.close(fd) }
            var timeout = timeval(tv_sec: 12, tv_usec: 0)
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw MySQLProbeError.unavailable
            }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = localPort.bigEndian
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { throw MySQLProbeError.unavailable }
            let deadline = Date().addingTimeInterval(12)
            func read(_ count: Int) throws -> [UInt8] {
                var result: [UInt8] = []
                while result.count < count {
                    try Task.checkCancellation()
                    guard Date() < deadline else { throw MySQLProbeError.timedOut }
                    var bytes = [UInt8](repeating: 0, count: count - result.count)
                    let received = Darwin.recv(fd, &bytes, bytes.count, 0)
                    if received < 0, errno == EINTR { continue }
                    guard received > 0 else {
                        if received < 0, errno == EAGAIN || errno == EWOULDBLOCK { throw MySQLProbeError.timedOut }
                        throw MySQLProbeError.unavailable
                    }
                    result.append(contentsOf: bytes.prefix(received))
                }
                return result
            }
            let header = try read(4)
            let count = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16
            guard header[3] == 0, count > 0, count <= 8192 else { throw MySQLProbeError.invalidGreeting }
            let packet = try read(count)
            if packet[0] == 255, packet.count >= 3 { throw MySQLProbeError.server(Int(packet[1]) | Int(packet[2]) << 8) }
            guard packet[0] == 10, let end = packet.dropFirst().firstIndex(of: 0), end > 1,
                  let version = String(bytes: packet[1..<end], encoding: .ascii) else { throw MySQLProbeError.invalidGreeting }
            return version
        }.value
    }
}
