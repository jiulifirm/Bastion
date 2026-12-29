import Darwin
import Foundation

/// Only the one-use password response travels over this current-user Unix socket.
public final class AskpassBroker: @unchecked Sendable {
    public let socketPath: String
    public let helper: URL
    private let directory: URL
    private let fd: Int32
    private let secret: Data
    private let lock = NSLock()
    private var stopped = false

    public init(secret: String, executable: URL) throws {
        guard !secret.isEmpty, secret.utf8.count <= 255 else { throw ClientError.credentialUnavailable }
        directory = URL(fileURLWithPath: "/tmp/bastion-askpass-\(UUID().uuidString)", isDirectory: true)
        socketPath = directory.appendingPathComponent("s").path
        helper = directory.appendingPathComponent("askpass")
        self.secret = Data(secret.utf8)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let quoted = "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        try Data("#!/bin/sh\nexec \(quoted) --ssh-askpass \"$@\"\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let socketFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        fd = socketFD
        guard socketFD >= 0 else { try? FileManager.default.removeItem(at: directory); throw ClientError.credentialUnavailable }
        var address = try Self.address(socketPath)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socketFD, $0, size) }
        }
        guard result == 0, Darwin.listen(socketFD, 1) == 0 else {
            Darwin.close(socketFD); try? FileManager.default.removeItem(at: directory)
            throw ClientError.credentialUnavailable
        }
        var timeout = timeval(tv_sec: 175, tv_usec: 0)
        _ = setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        DispatchQueue.global().async { [self] in serve() }
    }

    private func serve() {
        let peer = Darwin.accept(fd, nil, nil)
        defer { stop() }
        guard peer >= 0 else { return }
        defer { Darwin.close(peer) }
        var uid = uid_t(0), gid = gid_t(0)
        guard getpeereid(peer, &uid, &gid) == 0, uid == getuid() else { return }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(peer, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        _ = setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        secret.withUnsafeBytes { buffer in
            var sent = 0
            while sent < secret.count {
                let count = Darwin.send(peer, buffer.baseAddress!.advanced(by: sent), secret.count - sent, 0)
                if count <= 0 { return }
                sent += count
            }
        }
    }

    public func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        _ = shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        lock.unlock()
        try? FileManager.default.removeItem(at: directory)
    }

    public static func receive(socketPath: String) throws -> Data {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.credentialUnavailable }
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = try address(socketPath)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        guard withUnsafePointer(to: &address, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
        }) == 0 else { throw ClientError.credentialUnavailable }
        var uid = uid_t(0), gid = gid_t(0)
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { throw ClientError.credentialUnavailable }
        var output = Data()
        while true {
            var bytes = [UInt8](repeating: 0, count: 256)
            let count = Darwin.recv(fd, &bytes, bytes.count, 0)
            if count == 0 { break }
            guard count > 0, output.count + count <= 255 else { throw ClientError.credentialUnavailable }
            output.append(contentsOf: bytes.prefix(count))
        }
        guard !output.isEmpty else { throw ClientError.credentialUnavailable }
        return output
    }

    private static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw ClientError.credentialUnavailable }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in buffer.copyBytes(from: bytes) }
        return address
    }
}
