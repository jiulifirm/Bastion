import Darwin
import Foundation

/// Browser stdio and the private app socket carry bounded frames; nothing is written to a credential file.
public final class NativeMessagingHost: @unchecked Sendable {
    private let path: String
    private let origin: String
    private let input: Int32
    private let output: Int32
    private let serverValidator: @Sendable (pid_t) -> Bool
    private let launch: @Sendable () async throws -> Void
    private let ended: @Sendable () -> Void
    private let queue = DispatchQueue(label: "bastion.native-host")
    private let outputLock = NSLock()
    private var outputClosed = false
    private var peer: NativeSocketPeer?
    private var watcher: DispatchSourceFileSystemObject?
    private var stopped = false
    private var launching = false
    private var attempt = 0
    private var authenticated: Set<UUID> = []

    public init(path: String = NativeSocket.path, origin: String, allowedOrigin: String,
                serverValidator: @escaping @Sendable (pid_t) -> Bool,
                input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO,
                launch: @escaping @Sendable () async throws -> Void,
                ended: @escaping @Sendable () -> Void) throws {
        guard origin == allowedOrigin, origin.hasPrefix("chrome-extension://"), origin.hasSuffix("/") else {
            throw NativeBridgeError.untrustedPeer
        }
        self.path = path; self.origin = origin; self.input = input; self.output = output
        self.serverValidator = serverValidator
        self.launch = launch; self.ended = ended
    }

    public func start() throws {
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try NativeSocket.prepareDirectory(directory)
        let fd = Darwin.open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { throw NativeBridgeError.unavailable }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
        watcher = source
        source.setCancelHandler { Darwin.close(fd) }
        source.setEventHandler { [weak self] in self?.attempt = 0; self?.connect() }
        source.activate()
        queue.async { [self] in connect() }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { queue.async { [self] in stop(); ended() } }
            do {
                while var data = try NativeMessageIO.read(from: input) {
                    queue.async { [self, bytes = data] in receive(bytes) }
                    data.resetBytes(in: 0..<data.count)
                }
            } catch { }
        }
    }

    private func emit(_ data: Data) {
        outputLock.lock(); defer { outputLock.unlock() }
        guard !outputClosed else { return }
        do { try NativeMessageIO.write(data, to: output) }
        catch { queue.async { [weak self] in self?.stop(); self?.ended() } }
    }
    private func emit(_ value: [String: Any]) {
        if var bytes = try? NativeMessageIO.encode(value) {
            emit(bytes); bytes.resetBytes(in: 0..<bytes.count)
        }
    }
    private func unavailable() { emit(["type": "state", "available": false, "reason": "app-unavailable"]) }

    private func connect() {
        guard !stopped, peer == nil else { return }
        guard let fd = try? NativeSocket.connect(path) else {
            if attempt == 0 { unavailable() }
            // Only socket creation/closure or an explicit launch starts a bounded retry window.
            if attempt < 5 {
                let delay = min(2.0, 0.1 * pow(2, Double(attempt)))
                attempt += 1
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
            }
            return
        }
        guard let pid = NativeSocket.peerPID(fd), serverValidator(pid) else {
            Darwin.close(fd); stop(); ended(); return
        }
        let client = NativeSocketPeer(fd)
        peer = client
        do { try client.send(NativeMessageIO.encode(["type": "hello", "origin": origin])) }
        catch { client.stop() }
        client.read(message: { [weak self] data in
            self?.queue.async { [weak self] in
                guard let self, self.peer?.id == client.id, !self.stopped else { return }
                if let value = try? NativeMessageIO.object(data), value["type"] as? String == "state", value["available"] as? Bool == true {
                    self.authenticated.insert(client.id)
                }
                self.emit(data)
            }
        }, closed: { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, self.peer?.id == client.id else { return }
                self.peer = nil; self.attempt = 0
                // A new app build rejects a host with the old code signature. Let Chrome start the updated host.
                guard self.authenticated.remove(client.id) != nil else { self.stop(); self.ended(); return }
                if !self.stopped { self.connect() }
            }
        })
    }

    private func receive(_ data: Data) {
        guard !stopped, let value = try? NativeMessageIO.object(data),
              let type = value["type"] as? String, let id = NativeMessageIO.validID(value["id"]) else { return }
        if type == "launch" {
            guard !launching else { emit(["type": "response", "id": id, "ok": false, "code": "busy"]); return }
            launching = true
            Task { [self] in
                let ok: Bool
                do { try await launch(); ok = true } catch { ok = false }
                queue.async { [self] in
                    launching = false
                    emit(["type": "response", "id": id, "ok": ok])
                    attempt = 0; connect()
                }
            }
            return
        }
        guard ["delivery", "result"].contains(type) else {
            emit(["type": "response", "id": id, "ok": false, "code": "invalid-message"]); return
        }
        guard let peer else { emit(["type": "response", "id": id, "ok": false, "code": "app-unavailable"]); return }
        do { try peer.send(data) }
        catch { emit(["type": "response", "id": id, "ok": false, "code": "disconnected"]) }
    }

    private func stop() {
        guard !stopped else { return }
        stopped = true; watcher?.cancel(); peer?.stop(); peer = nil
        outputLock.lock(); outputClosed = true; outputLock.unlock()
    }
    deinit { watcher?.cancel() }
}
