import Foundation
import Testing
@testable import BastionProtocol

private struct VendorFixture: Decodable {
    let name: String
    let uri: String
    let expected: [String: String]
    let vendorVerified: Bool
}

private struct MalformedInput: Sendable, CustomTestStringConvertible {
    let name: String
    let uri: String
    var testDescription: String { name }
}

private func loadFixtures() throws -> [VendorFixture] {
    let url = try #require(Bundle.module.url(forResource: "vendor-fixtures", withExtension: "json"))
    return try JSONDecoder().decode([VendorFixture].self, from: Data(contentsOf: url))
}

@Test("Matches Windows SsoTool", arguments: [
    "db2", "mysql", "sqlserver", "oracle", "postgresql", "gaussdb", "dm", "ftp", "sftp", "rdp",
    "mysql_numeric", "oracle_numeric",
])
func matchesVendorFixture(name: String) throws {
    let fixture = try #require(loadFixtures().first { $0.name == name })
    #expect(fixture.vendorVerified)
    let fields = try SsoEnvelope.decode(fixture.uri)
    for (key, value) in fixture.expected {
        #expect(fields[key] == value)
    }
}

@Test("Accepts the browser's trailing slash")
func acceptsTrailingSlash() throws {
    let fixture = try #require(loadFixtures().first)
    #expect(try SsoEnvelope.decode(fixture.uri + "/") == SsoEnvelope.decode(fixture.uri))
}

@Test("An encrypted MySQL response decodes without the custom URL wrapper")
func decodesDatabasePayload() throws {
    // Inner payload from the offline mysql_numeric Windows fixture.
    let payload = "01234567lDfzHa8t89abcdefWi6gZhzaG5ajR1UV_BDvl4SeZjfIBAi0G-RRHOMCXJbXOb2vBIwWiO358r1B0cjkYbQFKyrdFz4jgQv7aSLumHWAXVotf6oUGSjk8dnvEQwh-_AyP-ahy3rLjr4ZokQgImjl9GOMsOAi9e8Fto6HX6wiJryvh8dQBozqbGswMZd9hbEaYtWJAq5xZA9udh_hAnl1bmBIW0TSLyWj5bs6nWTmrZg-ptG9IB-R0vP2nwicdrfuwDFewWl6guBWbGC37L3CSeMNCNTOoggSS1WjwGnwDQkn_M3aFxddMN8fFF6q2Fl5Oxq5s6nE1BYw5Bkal_n_U153KJnPNw=="
    let fixture = try #require(loadFixtures().first { $0.name == "mysql_numeric" })
    #expect(try SsoEnvelope.decodeDatabasePayload(payload) == SsoEnvelope.decode(fixture.uri))
    #expect(throws: SsoProtocolError.malformedEnvelope) { try SsoEnvelope.decode("ssodb://" + payload) }
}

@Test("Rejects malformed input", arguments: [
    MalformedInput(name: "empty", uri: ""),
    MalformedInput(name: "wrong scheme", uri: "https://example.invalid"),
    MalformedInput(name: "truncated", uri: "ssosecdb://abc"),
    MalformedInput(name: "invalid block", uri: "ssosecdb://" + String(repeating: "A", count: 30)),
    MalformedInput(name: "oversized", uri: "ssosecdb://" + String(repeating: "A", count: 65_536)),
    MalformedInput(name: "non-ASCII", uri: "ssosecdb://" + String(repeating: "中", count: 30)),
])
private func rejectsMalformedInput(input: MalformedInput) {
    #expect(throws: SsoProtocolError.malformedEnvelope) {
        try SsoEnvelope.decode(input.uri)
    }
}

@Test("Ciphertext damage returns a sanitized protocol error")
func rejectsDamagedCiphertext() throws {
    let fixture = try #require(loadFixtures().first)
    // Ciphertext starts after the scheme and the first eight bytes of the IV.
    var bytes = Array(fixture.uri.utf8)
    let index = "ssosecdb://".utf8.count + 8
    bytes[index] = bytes[index] == 65 ? 66 : 65
    #expect(throws: SsoProtocolError.self) {
        try SsoEnvelope.decode(String(decoding: bytes, as: UTF8.self))
    }
}
