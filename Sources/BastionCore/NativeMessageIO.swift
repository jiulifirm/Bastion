import Darwin
import Foundation

public enum NativeBridgeError: Error, Equatable {
    case invalidMessage, unavailable, disconnected, timedOut, untrustedPeer, occupied, busy
}

public enum NativeMessageIO {
    public static let maximumLength = 131_072

    public static func object(_ data: Data) throws -> [String: Any] {
        guard !data.isEmpty, data.count <= maximumLength,
              let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeBridgeError.invalidMessage
        }
        return value
    }

    public static func encode(_ value: [String: Any]) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: value)
        guard data.count <= maximumLength else { throw NativeBridgeError.invalidMessage }
        return data
    }

    public static func read(from fd: Int32) throws -> Data? {
        func exact(_ count: Int, allowEOF: Bool = false) throws -> Data? {
            var data = Data(count: count)
            var offset = 0
            while offset < count {
                let received = data.withUnsafeMutableBytes {
                    Darwin.read(fd, $0.baseAddress!.advanced(by: offset), count - offset)
                }
                if received < 0, errno == EINTR { continue }
                if received == 0, offset == 0, allowEOF { return nil }
                guard received > 0 else {
                    data.resetBytes(in: 0..<data.count)
                    throw NativeBridgeError.disconnected
                }
                offset += received
            }
            return data
        }
        guard let header = try exact(4, allowEOF: true) else { return nil }
        let length = header.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << ($1.offset * 8) }
        guard length > 0, length <= maximumLength else { throw NativeBridgeError.invalidMessage }
        guard let body = try exact(Int(length)) else { throw NativeBridgeError.disconnected }
        _ = try object(body)
        return body
    }

    public static func write(_ data: Data, to fd: Int32) throws {
        _ = try object(data)
        var length = UInt32(data.count).littleEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(data)
        defer { frame.resetBytes(in: 0..<frame.count) }
        try frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < frame.count {
                let sent = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), frame.count - offset)
                if sent < 0, errno == EINTR { continue }
                guard sent > 0 else { throw NativeBridgeError.disconnected }
                offset += sent
            }
        }
    }

    public static func validID(_ value: Any?) -> String? {
        guard let id = value as? String, UUID(uuidString: id) != nil else { return nil }
        return id
    }
}

public enum NativeSocket {
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Bastion", isDirectory: true)
    }
    public static var path: String { directory.appendingPathComponent("extension.sock").path }
    public static var mcpPath: String { directory.appendingPathComponent("mcp.sock").path }

    public static func prepareDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFDIR else {
            throw NativeBridgeError.untrustedPeer
        }
        guard chmod(url.path, 0o700) == 0 else { throw NativeBridgeError.unavailable }
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw NativeBridgeError.unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    public static func connect(_ path: String) throws -> Int32 {
        var address = try address(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NativeBridgeError.unavailable }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        var uid = uid_t(0), gid = gid_t(0)
        guard result == 0, getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
            Darwin.close(fd); throw NativeBridgeError.unavailable
        }
        configure(fd)
        return fd
    }

    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    static func peerPID(_ fd: Int32) -> pid_t? {
        var pid = pid_t(0), length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return nil }
        return pid
    }
}

/// The reader owns close(); stop only shuts down the socket so a blocked read can finish safely.
final class NativeSocketPeer: @unchecked Sendable {
    let id = UUID()
    let fd: Int32
    private let writeLock = NSLock()
    private var stopped = false

    init(_ fd: Int32) { self.fd = fd; NativeSocket.configure(fd) }
    func send(_ data: Data) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        guard !stopped else { throw NativeBridgeError.disconnected }
        try NativeMessageIO.write(data, to: fd)
    }
    func stop() {
        writeLock.lock(); defer { writeLock.unlock() }
        if !stopped { stopped = true; Darwin.shutdown(fd, SHUT_RDWR) }
    }
    func read(message: @escaping @Sendable (Data) -> Void, closed: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { stop(); Darwin.close(fd); closed() }
            do {
                while var data = try NativeMessageIO.read(from: fd) {
                    message(data)
                    data.resetBytes(in: 0..<data.count)
                }
            } catch { }
        }
    }
}
