import BastionProtocol
import Foundation

public enum BastionError: Error, Equatable, Sendable {
    case invalidSession, untrustedGateway, unsupportedProtocol
    case alreadyStarted, cancelled, listenerFailed, handshakeFailed, timedOut
    case portalRejected, certificateRejected
    case portalTransport(Int), portalHTTP(Int), portalBusiness(Int)
}

public enum DatabaseKind: Int, CaseIterable, Sendable {
    case db2 = 7, mysql = 8, sqlServer = 9, oracle = 10, postgresql = 13, gaussDB = 14, dm = 15

    public var name: String {
        switch self {
        case .db2: "DB2"
        case .mysql: "MySQL"
        case .sqlServer: "SQL Server"
        case .oracle: "Oracle"
        case .postgresql: "PostgreSQL"
        case .gaussDB: "GaussDB"
        case .dm: "DM"
        }
    }

    public var gatewayPort: UInt16 {
        switch self {
        case .db2: 50000
        case .mysql: 33306
        case .sqlServer: 1433
        case .oracle: 1521
        case .postgresql: 15432
        case .gaussDB: 18000
        case .dm: 15236
        }
    }
}

public struct DatabaseSession: Sendable {
    public let kind: DatabaseKind
    public let gateway: String
    public let webPort: UInt16
    public let sessionID: String
    public let username: String
    public let password: String
    public let database: String
    public let resourceHost: String
    public let resourcePort: UInt16
    public let oracleServiceType: String
    public let oracleRole: String

    public init(fields: [String: String], allowedGateway: String, legacyMySQLResource: MySQLResource? = nil) throws {
        guard fields["action"] == "db", let raw = fields["type"].flatMap(Int.init),
              let kind = DatabaseKind(rawValue: raw) else { throw BastionError.unsupportedProtocol }
        guard let gateway = fields["yxzIp"], gateway.lowercased() == allowedGateway.lowercased(),
              !gateway.isEmpty, !gateway.contains(where: { "/\\@?#\r\n\0".contains($0) }) else {
            throw BastionError.untrustedGateway
        }
        if let legacyMySQLResource {
            guard gateway == GatewayPolicy.privateCloud.host, kind == .mysql, legacyMySQLResource.isValid else {
                throw BastionError.invalidSession
            }
        }
        // The private portal's legacy ticket can omit the destination recorded in its catalog.
        let destination = fields["dbIp"] ?? legacyMySQLResource?.host
        let destinationPort = fields["dbPort"] ?? legacyMySQLResource.map { String($0.port) }
        guard let ticket = fields["sessionId"], let user = fields["username"],
              Self.validHandshakeField(ticket), Self.validHandshakeField(user),
              let password = fields["password"], !password.isEmpty,
              let resource = destination, !resource.isEmpty,
              let port = destinationPort.flatMap(UInt16.init), port > 0,
              fields["protocol"] == nil || fields["protocol"] == "https:" else {
            throw BastionError.invalidSession
        }
        let webPortText = fields["webPort"].flatMap { $0.isEmpty ? nil : $0 } ?? "443"
        guard let webPort = UInt16(webPortText), webPort == 443 else { throw BastionError.untrustedGateway }
        self.kind = kind
        self.gateway = gateway
        self.webPort = webPort
        sessionID = ticket
        username = user
        self.password = password
        database = fields["dbname"] ?? ""
        resourceHost = resource
        resourcePort = port
        oracleServiceType = fields["dbServiceType"] ?? ""
        oracleRole = fields["oracleRole"] ?? ""
        if let legacyMySQLResource, !legacyMySQLResource.matches(self) { throw BastionError.invalidSession }
    }

    private static func validHandshakeField(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 &&
            !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public var handshake: Data {
        let ticket = Array(sessionID.utf8), user = Array(username.utf8)
        return Data(Array("yab".utf8) + [UInt8(ticket.count)] + ticket + [UInt8(user.count)] + user)
    }

    public var sourceName: String {
        let instance = gateway == GatewayPolicy.privateCloud.host ? " · \(gateway)" : ""
        return "Bastion\(instance) · \(kind.name) · \(resourceHost):\(resourcePort)" +
            (database.isEmpty ? "" : " / \(database)")
    }
}
