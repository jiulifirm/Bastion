import Foundation

public enum DataGripProjects {
    public static func isProject(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return url.isFileURL && FileManager.default.fileExists(atPath: url.appendingPathComponent(".idea").path,
                                                               isDirectory: &directory) && directory.boolValue
    }

    public static func automatic(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let manager = FileManager.default
        let settings = home.appendingPathComponent("Library/Application Support/JetBrains", isDirectory: true)
        let version = (Bundle(url: URL(fileURLWithPath: "/Applications/DataGrip.app"))?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .split(separator: ".").prefix(2).joined(separator: ".")
        let directories = (try? manager.contentsOfDirectory(at: settings, includingPropertiesForKeys: nil,
                                                            options: .skipsHiddenFiles)) ?? []
        let files = directories.filter { $0.lastPathComponent.hasPrefix("DataGrip") }
            .map { $0.appendingPathComponent("options/recentProjects.xml") }
            .filter { manager.fileExists(atPath: $0.path) }
            .sorted { left, right in
                let preferred = version.map { "DataGrip" + $0 }
                let l = left.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == preferred
                let r = right.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == preferred
                if l != r { return l }
                let ld = (try? left.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rd = (try? right.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return ld > rd
            }
        for file in files {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_048_576,
                  let data = try? Data(contentsOf: file), data.range(of: Data("<!DOCTYPE".utf8)) == nil else { continue }
            let history = ProjectHistory()
            let parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            parser.delegate = history
            guard parser.parse() else { continue }
            func project(_ path: String) -> URL? {
                let expanded = path.replacingOccurrences(of: "$USER_HOME$", with: home.path)
                guard expanded.hasPrefix("/"), !expanded.contains("\0") else { return nil }
                let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
                return isProject(url) ? url : nil
            }
            let opened = Array(Set(history.opened.compactMap(project)))
            if !opened.isEmpty { return opened.count == 1 ? opened[0] : nil }
            if let last = history.lastOpened.flatMap(project) { return last }
        }
        let fallback = home.appendingPathComponent("DataGripProjects/default", isDirectory: true)
        return isProject(fallback) ? fallback : nil
    }
}

private final class ProjectHistory: NSObject, XMLParserDelegate {
    var opened: [String] = []
    var lastOpened: String?
    private var depth = 0
    private var additionalDepth: Int?
    private var entryDepth: Int?
    private var entry: String?

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String]) {
        depth += 1
        if elementName == "option", attributes["name"] == "additionalInfo" { additionalDepth = depth }
        if elementName == "entry", additionalDepth != nil, entryDepth == nil {
            entryDepth = depth
            entry = attributes["key"]
        }
        if elementName == "RecentProjectMetaInfo", attributes["opened"] == "true", let entry { opened.append(entry) }
        if elementName == "option", attributes["name"] == "lastOpenedProject" { lastOpened = attributes["value"] }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if entryDepth == depth { entryDepth = nil; entry = nil }
        if additionalDepth == depth { additionalDepth = nil }
        depth -= 1
    }
}
