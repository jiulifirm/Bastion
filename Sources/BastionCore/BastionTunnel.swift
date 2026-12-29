import Darwin
import Foundation

/// Listener state is serialized; each relay uses blocking socket backpressure on owned worker threads.
public final class BastionTunnel: @unchecked Sendable {
    private var session: DatabaseSession
    private let upstreamHost: String
    private let upstreamPort: UInt16
    private let halfCloseIdleTimeout: TimeInterval
    private let queue = DispatchQueue(label: "io.github.jiulifirm.bastion.tunnel")
    private var listener: DispatchSourceRead?
    private var listenerFD: Int32 = -1
    private var relays: [UUID: SocketRelay] = [:]

    public convenience init(session: DatabaseSession) {
        self.init(session: session, upstreamHost: session.gateway, upstreamPort: session.kind.gatewayPort)
    }

    init(session: DatabaseSession, upstreamHost: String, upstreamPort: UInt16, halfCloseIdleTimeout: TimeInterval = 15) {
        self.session = session
        self.upstreamHost = upstreamHost
        self.upstreamPort = upstreamPort
        self.halfCloseIdleTimeout = halfCloseIdleTimeout
    }

    public func start(localPort: UInt16 = 0) async throws -> UInt16 {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard listener == nil else { continuation.resume(throwing: BastionError.alreadyStarted); return }
                    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                    guard fd >= 0 else { continuation.resume(throwing: BastionError.listenerFailed); return }
                    var reuse: Int32 = 1
                    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
                    var address = sockaddr_in()
                    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    address.sin_family = sa_family_t(AF_INET)
                    address.sin_addr.s_addr = inet_addr("127.0.0.1")
                    address.sin_port = localPort.bigEndian
                    let size = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let bound = withUnsafePointer(to: &address) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, size) }
                    }
                    guard bound == 0 else {
                        let error = localPort > 0 && errno == EADDRINUSE
                            ? FixedPortError.occupied(localPort) as any Error : BastionError.listenerFailed
                        Darwin.close(fd); continuation.resume(throwing: error); return
                    }
                    var actualSize = size
                    let named = withUnsafeMutablePointer(to: &address) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &actualSize) }
                    }
                    guard named == 0, Darwin.listen(fd, 64) == 0,
                          fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
                        Darwin.close(fd); continuation.resume(throwing: BastionError.listenerFailed); return
                    }
                    listenerFD = fd
                    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                    source.setEventHandler { [weak self] in self?.acceptConnections(fd) }
                    source.setCancelHandler { Darwin.close(fd) }
                    listener = source
                    source.resume()
                    continuation.resume(returning: UInt16(bigEndian: address.sin_port))
                }
            }
            if Task.isCancelled { await stop(); throw BastionError.cancelled }
            return port
        } onCancel: { self.queue.async { self.close() } }
    }

    public func stop() async {
        await withCheckedContinuation { continuation in
            queue.async { self.close { continuation.resume() } }
        }
    }

    public func replaceSession(_ next: DatabaseSession) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard session.kind == next.kind, session.gateway == next.gateway,
                      session.resourceHost == next.resourceHost, session.resourcePort == next.resourcePort,
                      session.username == next.username, session.database == next.database else {
                    continuation.resume(throwing: BastionError.invalidSession); return
                }
                // Existing relays retain their handshake; only new connections use the fresh ticket.
                session = next
                continuation.resume()
            }
        }
    }

    public func connectionCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.relays.count) }
        }
    }

    private func acceptConnections(_ fd: Int32) {
        guard listenerFD == fd else { return }
        while true {
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 { return }
            guard relays.count < 64 else { Darwin.close(client); continue }
            let id = UUID()
            let relay = SocketRelay(local: client, host: upstreamHost, port: upstreamPort,
                                    handshake: session.handshake, halfCloseIdleTimeout: halfCloseIdleTimeout) {
                [weak self] in
                self?.queue.async { [weak self] in self?.relays.removeValue(forKey: id) }
            }
            relays[id] = relay
            relay.start()
        }
    }

    private func close(completion: (@Sendable () -> Void)? = nil) {
        let active = Array(relays.values)
        relays.removeAll()
        active.forEach { $0.cancel() }
        guard let source = listener else { completion?(); return }
        let fd = listenerFD
        listener = nil
        listenerFD = -1
        source.setCancelHandler { Darwin.close(fd); completion?() }
        source.cancel()
    }

    deinit { listener?.cancel(); relays.values.forEach { $0.cancel() } }
}

private final class SocketRelay: @unchecked Sendable {
    let local: Int32
    let host: String
    let port: UInt16
    let handshake: Data
    let halfCloseIdleTimeout: TimeInterval
    let onClose: @Sendable () -> Void
    let lock = NSLock()
    var remote: Int32 = -1
    var cancelled = false
    var finished = false
    private var halfClosed = false
    private var lastProgress: TimeInterval = 0

    init(local: Int32, host: String, port: UInt16, handshake: Data,
         halfCloseIdleTimeout: TimeInterval, onClose: @escaping @Sendable () -> Void) {
        self.local = local
        self.host = host
        self.port = port
        self.handshake = handshake
        self.halfCloseIdleTimeout = halfCloseIdleTimeout
        self.onClose = onClose
    }

    func start() { DispatchQueue.global().async { [self] in run() } }

    func cancel() {
        lock.withLock { cancelLocked() }
    }

    private func cancelLocked() {
        guard !finished, !cancelled else { return }
        cancelled = true
        _ = shutdown(local, SHUT_RDWR)
        if remote >= 0 { _ = shutdown(remote, SHUT_RDWR) }
    }

    private func finish() {
        lock.withLock {
            finished = true
            Darwin.close(local)
            if remote >= 0 { Darwin.close(remote); remote = -1 }
        }
        onClose()
    }

    func run() {
        do {
            try configure(local, timeout: 0)
            let fd = try connectUpstream()
            try sendAll(fd, handshake)
            var acknowledgement = Data()
            while acknowledgement.count < 7 {
                var bytes = [UInt8](repeating: 0, count: 7 - acknowledgement.count)
                let count = Darwin.recv(fd, &bytes, bytes.count, 0)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw BastionError.handshakeFailed }
                acknowledgement.append(contentsOf: bytes.prefix(count))
            }
            guard acknowledgement == Data("success".utf8) else { throw BastionError.handshakeFailed }
            try configure(fd, timeout: 0)
            let upstream = DispatchGroup()
            DispatchQueue.global().async(group: upstream) { [self] in pump(from: local, to: fd) }
            pump(from: fd, to: local)
            // Cleanup runs after both directions exit without parking a worker on a group wait.
            upstream.notify(queue: .main) { [self] in finish() }
        } catch {
            cancel()
            finish()
        }
    }

    func connectUpstream() throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let address = result else {
            throw BastionError.handshakeFailed
        }
        defer { freeaddrinfo(result) }
        let fd = Darwin.socket(address.pointee.ai_family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw BastionError.handshakeFailed }
        lock.lock()
        if cancelled { lock.unlock(); Darwin.close(fd); throw BastionError.cancelled }
        remote = fd
        lock.unlock()
        try configure(fd, timeout: 10)
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw BastionError.handshakeFailed }
        let connected = Darwin.connect(fd, address.pointee.ai_addr, address.pointee.ai_addrlen)
        if connected != 0 {
            guard errno == EINPROGRESS else { throw BastionError.handshakeFailed }
            var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard Darwin.poll(&event, 1, 10_000) > 0 else { throw BastionError.timedOut }
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                throw BastionError.handshakeFailed
            }
        }
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK) == 0 else { throw BastionError.handshakeFailed }
        return fd
    }

    func configure(_ fd: Int32, timeout: Int) throws {
        var value = timeval(tv_sec: timeout, tv_usec: 0)
        var one: Int32 = 1
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw BastionError.handshakeFailed
        }
    }

    func pump(from source: Int32, to destination: Int32) {
        var bytes = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.recv(source, &bytes, bytes.count, 0)
            if count < 0, errno == EINTR { continue }
            if count == 0 {
                _ = shutdown(destination, SHUT_WR)
                noteHalfClose()
                return
            }
            guard count > 0 else { cancel(); return }
            do {
                try sendAll(destination, Data(bytes.prefix(count)))
                lock.withLock {
                    if halfClosed { lastProgress = ProcessInfo.processInfo.systemUptime }
                }
            } catch { cancel(); return }
        }
    }

    private func noteHalfClose() {
        let first = lock.withLock {
            guard !halfClosed, !finished, !cancelled else { return false }
            halfClosed = true
            lastProgress = ProcessInfo.processInfo.systemUptime
            return true
        }
        if first { scheduleHalfCloseCheck(after: halfCloseIdleTimeout) }
    }

    private func scheduleHalfCloseCheck(after delay: TimeInterval) {
        // The timer must still run if the blocking socket workers are saturated.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let remaining = lock.withLock { () -> TimeInterval? in
                guard !finished, !cancelled else { return nil }
                let remaining = halfCloseIdleTimeout - (ProcessInfo.processInfo.systemUptime - lastProgress)
                if remaining > 0 { return remaining }
                cancelLocked()
                return nil
            }
            if let remaining { scheduleHalfCloseCheck(after: remaining) }
        }
    }

    func sendAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var position = 0
            while position < data.count {
                let count = Darwin.send(fd, bytes.baseAddress!.advanced(by: position), data.count - position, 0)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw BastionError.handshakeFailed }
                position += count
            }
        }
    }
}
