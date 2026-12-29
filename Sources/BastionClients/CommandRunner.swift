import Foundation

public enum ClientError: Error, Equatable, Sendable {
    case unavailable, running, failed, timedOut, cancelled, invalidResponse, missingDriver, invalidPath, credentialUnavailable
}

enum CommandRunner {
    static func run(_ executable: URL, arguments: [String], input: Data = Data(),
                    environment: [String: String]? = nil, timeout: TimeInterval = 90,
                    captureStandardError: Bool = false) async throws -> Data {
        let command = OwnedCommand(executable: executable, arguments: arguments, input: input,
                                   environment: environment, captureStandardError: captureStandardError)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                command.begin(continuation, timeout: timeout)
            }
        } onCancel: { command.abort(.cancelled) }
    }
}

private final class OwnedCommand: @unchecked Sendable {
    let process = Process()
    let input: Data
    let lock = NSLock()
    var continuation: CheckedContinuation<Data, any Error>?
    var finished = false
    var cancelled: ClientError?
    let captureStandardError: Bool

    init(executable: URL, arguments: [String], input: Data, environment: [String: String]?, captureStandardError: Bool) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        self.input = input
        self.captureStandardError = captureStandardError
    }

    func begin(_ continuation: CheckedContinuation<Data, any Error>, timeout: TimeInterval) {
        lock.lock()
        if let cancelled { lock.unlock(); continuation.resume(throwing: cancelled); return }
        self.continuation = continuation
        lock.unlock()
        DispatchQueue.global().async { [self] in execute() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.abort(.timedOut) }
    }

    func execute() {
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = captureStandardError ? stdout : FileHandle.nullDevice
        lock.lock()
        if finished { lock.unlock(); return }
        do { try process.run() } catch {
            lock.unlock(); complete(.failure(ClientError.unavailable)); return
        }
        lock.unlock()
        let writer = DispatchGroup()
        writer.enter()
        DispatchQueue.global().async { [self] in
            defer { writer.leave() }
            do { try stdin.fileHandleForWriting.write(contentsOf: input) } catch { abort(.failed) }
            try? stdin.fileHandleForWriting.close()
        }
        var output = Data()
        do {
            while let chunk = try stdout.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
                guard output.count + chunk.count <= 1_048_576 else { abort(.invalidResponse); break }
                output.append(chunk)
            }
        } catch { abort(.failed) }
        process.waitUntilExit()
        writer.wait()
        if process.terminationStatus == 0 { complete(.success(output)) } else { complete(.failure(ClientError.failed)) }
    }

    func abort(_ error: ClientError) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        cancelled = error
        if process.isRunning { process.terminate() }
        lock.unlock()
        complete(.failure(error))
    }

    func complete(_ result: Result<Data, any Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}
