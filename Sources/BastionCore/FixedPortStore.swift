import Darwin
import Foundation

public enum FixedPortError: Error, Equatable { case invalidStore, exhausted, occupied(UInt16) }

/// Stores resource identities and ports only; session tickets and credentials remain in memory.
@MainActor public final class FixedPortStore {
    private let defaults: UserDefaults
    private var ports: [String: UInt16]
    private static let preference = "FixedDatabasePortsV1"

    public init(defaults: UserDefaults = .standard) throws {
        self.defaults = defaults
        if defaults.object(forKey: Self.preference) != nil {
            guard let data = defaults.data(forKey: Self.preference),
                  let stored = try? JSONDecoder().decode([String: UInt16].self, from: data),
                  stored.values.allSatisfy({ $0 >= 1024 }), Set(stored.values).count == stored.count else {
                throw FixedPortError.invalidStore
            }
            ports = stored
        } else { ports = [:] }
    }

    public func port(for identity: String) throws -> UInt16 {
        if let port = ports[identity] { return port }
        let used = Set(ports.values)
        guard let port = (33060...33999).lazy.map(UInt16.init).first(where: {
            !used.contains($0) && Self.available($0)
        }) else { throw FixedPortError.exhausted }
        var updated = ports
        updated[identity] = port
        defaults.set(try JSONEncoder().encode(updated), forKey: Self.preference)
        ports = updated
        return port
    }

    private static func available(_ port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}
