#if os(macOS)
import Foundation

/// Panel-local preferences. Keep the original filter expression for replay.
package struct SearchHistory {
    private let defaults: UserDefaults
    package private(set) var recent: [String]
    package private(set) var queries: [String]
    package private(set) var paths: [String]
    package var isPrivate: Bool {
        didSet { defaults.set(isPrivate, forKey: "panel.private") }
    }

    package init(defaults: UserDefaults) {
        self.defaults = defaults
        recent = defaults.stringArray(forKey: "panel.recent") ?? []
        queries = defaults.stringArray(forKey: "panel.queries") ?? []
        paths = defaults.stringArray(forKey: "panel.paths") ?? []
        isPrivate = defaults.bool(forKey: "panel.private")
    }

    package mutating func commit(_ raw: String) {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isPrivate, !query.isEmpty else { return }
        recent = [query] + recent.filter { $0 != query }.prefix(19)
        defaults.set(recent, forKey: "panel.recent")
    }

    package mutating func clear() {
        recent = []
        defaults.removeObject(forKey: "panel.recent")
    }

    package mutating func toggleQuery(_ query: String) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if queries.contains(query) { queries.removeAll { $0 == query } }
        else if !isPrivate { queries.insert(query, at: 0) }
        defaults.set(queries, forKey: "panel.queries")
    }

    package mutating func toggleFile(_ path: String) {
        guard path.hasPrefix("/") else { return }
        if paths.contains(path) { paths.removeAll { $0 == path } }
        else if !isPrivate { paths.insert(path, at: 0) }
        defaults.set(paths, forKey: "panel.paths")
    }

    // Check only on demand. A missing pin stays removable.
    package func availableFile(_ path: String) -> URL? {
        var directory: ObjCBool = false
        guard paths.contains(path), path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: path, isDirectory: &directory),
              !directory.boolValue, FileManager.default.isReadableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: false)
    }
}
#endif
