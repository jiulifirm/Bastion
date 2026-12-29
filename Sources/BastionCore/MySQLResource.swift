import Foundation

public struct MySQLResource: Codable, Equatable, Sendable {
    public let id: Int
    public let accountID: Int
    public let name: String
    public let accountName: String
    public let host: String
    public let port: UInt16

    public var key: String { "mysql:\(id):\(accountID):\(host.lowercased()):\(port)" }
    public var isValid: Bool {
        id > 0 && accountID > 0 && port > 0 && !name.isEmpty && name.utf8.count <= 512 &&
            !accountName.isEmpty && accountName.utf8.count <= 255 && !host.isEmpty && host.utf8.count <= 255 &&
            !host.contains(where: { "/\\@?#\r\n\0".contains($0) })
    }

    public func matches(_ session: DatabaseSession) -> Bool {
        session.kind == .mysql && session.resourceHost.lowercased() == host.lowercased() &&
            session.resourcePort == port && session.username == accountName
    }
}

public struct PortalDelivery: Codable, Sendable {
    public let kind: String
    public let resources: [MySQLResource]?
    public let resource: MySQLResource?
    public let uri: String?
    public let encryptedDB: String?

    public func isValid(for gateway: GatewayPolicy = .current) -> Bool {
        switch kind {
        case "mysql-catalog":
            guard let resources, resources.count <= 256, resource == nil, uri == nil, encryptedDB == nil else { return false }
            return resources.allSatisfy(\.isValid) && Set(resources.map(\.key)).count == resources.count
        case "mysql-session":
            guard resources == nil, resource?.isValid == true else { return false }
            if let encryptedDB {
                return gateway.host == GatewayPolicy.privateCloud.host && uri == nil && encryptedDB.utf8.count > 24
            }
            return uri?.hasPrefix("ssosecdb://") == true
        default: return false
        }
    }
}
