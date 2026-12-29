import Foundation
import Testing
@testable import BastionClients

@Test("DataGrip project discovery follows the opened project instead of a stale last project")
func dataGripOpenedProject() throws {
    let home = try projectHome()
    defer { try? FileManager.default.removeItem(at: home) }
    try writeHistory(home, opened: ["current"], last: "previous")
    #expect(DataGripProjects.automatic(home: home)?.lastPathComponent == "current")
}

@Test("Multiple open DataGrip projects require a choice and never silently select default")
func dataGripAmbiguousProjects() throws {
    let home = try projectHome()
    defer { try? FileManager.default.removeItem(at: home) }
    try writeHistory(home, opened: ["current", "previous"], last: "current")
    #expect(DataGripProjects.automatic(home: home) == nil)
}

@Test("A closed IDE uses its last project; missing history uses only an existing default project")
func dataGripLastProject() throws {
    let home = try projectHome()
    defer { try? FileManager.default.removeItem(at: home) }
    #expect(DataGripProjects.automatic(home: home)?.lastPathComponent == "default")
    try writeHistory(home, opened: [], last: "previous")
    #expect(DataGripProjects.automatic(home: home)?.lastPathComponent == "previous")
}

private func projectHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("bastion-project-test-" + UUID().uuidString)
    for name in ["current", "previous", "default"] {
        try FileManager.default.createDirectory(at: home.appendingPathComponent("DataGripProjects/\(name)/.idea"),
                                                withIntermediateDirectories: true)
    }
    return home
}

private func writeHistory(_ home: URL, opened: [String], last: String) throws {
    let directory = home.appendingPathComponent("Library/Application Support/JetBrains/DataGrip2026.2/options")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let entries = opened.map {
        "<entry key=\"$USER_HOME$/DataGripProjects/\($0)\"><value><RecentProjectMetaInfo opened=\"true\"/></value></entry>"
    }.joined()
    let xml = "<application><component name=\"RecentProjectsManager\"><option name=\"additionalInfo\"><map>\(entries)</map></option><option name=\"lastOpenedProject\" value=\"$USER_HOME$/DataGripProjects/\(last)\"/></component></application>"
    try Data(xml.utf8).write(to: directory.appendingPathComponent("recentProjects.xml"))
}
