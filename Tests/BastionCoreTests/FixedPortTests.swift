import Foundation
import Testing
@testable import BastionCore

@Test("Fixed resource ports survive store recreation and remain distinct")
@MainActor func fixedPortsPersist() throws {
    let suite = "bastion-fixed-port-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try FixedPortStore(defaults: defaults)
    let resource = "mysql:1:10:192.0.2.1:3306"
    let publicKey = GatewayPolicy.current.host + "|" + resource
    let privateKey = GatewayPolicy.privateCloud.host + "|" + resource
    let first = try store.port(for: publicKey)
    let second = try store.port(for: privateKey)
    #expect(first != second)
    let reloaded = try FixedPortStore(defaults: defaults)
    #expect(try reloaded.port(for: publicKey) == first)
    #expect(try reloaded.port(for: privateKey) == second)
    let raw = try #require(defaults.data(forKey: "FixedDatabasePortsV1"))
    #expect(!String(decoding: raw, as: UTF8.self).contains("password"))
    defaults.set(Data("{\"one\":33060,\"two\":33060}".utf8), forKey: "FixedDatabasePortsV1")
    #expect(throws: FixedPortError.invalidStore) { try FixedPortStore(defaults: defaults) }
}

@Test("Structured portal delivery requires valid distinct MySQL resource identities")
func validatesMySQLCatalog() throws {
    func valid(_ json: String) throws -> Bool { try JSONDecoder().decode(PortalDelivery.self, from: Data(json.utf8)).isValid() }
    let resource = #"{"id":1,"accountID":2,"name":"OFFLINE","accountName":"root","host":"192.0.2.1","port":3306}"#
    #expect(try valid("{\"kind\":\"mysql-catalog\",\"resources\":[\(resource)]}"))
    #expect(try !valid("{\"kind\":\"mysql-catalog\",\"resources\":[\(resource),\(resource)]}"))
    #expect(try !valid("{\"kind\":\"unexpected\",\"resources\":[]}"))
    #expect(try !valid("{\"kind\":\"mysql-session\",\"resource\":\(resource),\"uri\":\"https://example.com\"}"))
}
