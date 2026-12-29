import Darwin
import Foundation

/// A single current-user connection receives a freshly generated login payload.
public final class PortalLoginBroker: @unchecked Sendable {
    public let socketPath: String
    private let queue = DispatchQueue(label: "bastion.portal-login")
    private let source: DispatchSourceRead
    private let timer: DispatchSourceTimer
    private let provider: @Sendable () throws -> Data
    private var finished = false

    public init(provider: @escaping @Sendable () throws -> Data) throws {
        self.provider = provider
        let directory = URL(fileURLWithPath: "/tmp/bastion-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        socketPath = directory.appendingPathComponent("s").path
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { try? FileManager.default.removeItem(at: directory); throw PortalLoginError.unavailable }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(fd); try? FileManager.default.removeItem(at: directory); throw PortalLoginError.unavailable
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 1) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            Darwin.close(fd); try? FileManager.default.removeItem(at: directory); throw PortalLoginError.unavailable
        }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        timer = DispatchSource.makeTimerSource(queue: queue)
        source.setCancelHandler { Darwin.close(fd); try? FileManager.default.removeItem(at: directory) }
        source.setEventHandler { [weak self] in self?.serve(fd) }
        timer.setEventHandler { [weak self] in self?.finish() }
        timer.schedule(deadline: .now() + 45)
        source.activate()
        timer.activate()
    }

    private func serve(_ listener: Int32) {
        guard !finished else { return }
        let peer = Darwin.accept(listener, nil, nil)
        guard peer >= 0 else { return }
        defer { Darwin.close(peer); finish() }
        var uid = uid_t(0), gid = gid_t(0)
        guard getpeereid(peer, &uid, &gid) == 0, uid == getuid() else { return }
        _ = fcntl(peer, F_SETFD, FD_CLOEXEC)
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) & ~O_NONBLOCK)
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(peer, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard var data = try? provider(), !data.isEmpty, data.count <= 16_384 else { return }
        defer { data.resetBytes(in: 0..<data.count) }
        data.withUnsafeBytes { buffer in
            var sent = 0
            while sent < data.count {
                let size = Darwin.send(peer, buffer.baseAddress!.advanced(by: sent), data.count - sent, 0)
                if size < 0 && errno == EINTR { continue }
                guard size > 0 else { return }
                sent += size
            }
        }
    }

    public func stop() { queue.async { [self] in finish() } }
    private func finish() {
        guard !finished else { return }
        finished = true
        source.cancel()
        timer.cancel()
    }
    deinit { source.cancel(); timer.cancel() }
}
