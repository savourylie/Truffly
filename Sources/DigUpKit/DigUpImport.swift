import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Detects an existing DigUp index and copies it into Truffly without modifying DigUp's files.
public enum DigUpImport {
    public static let digUpDefaultsDomain = "com.abdurrahim.DigUp"

    public struct Source: Sendable, Equatable {
        public let indexDirectory: URL
        public let indexFile: URL
        public let sizeBytes: Int64
        public let schemaVersion: Int
        public let codeIndexFile: URL?
        public let costsFile: URL?
        public let roots: [URL]
        public let excludedFolders: [URL]

        public var isCompatible: Bool {
            schemaVersion >= 0 && schemaVersion <= IndexStore.schemaVersion
        }
    }

    public enum ImportError: LocalizedError, Sendable {
        case missingSource
        case sameDirectory
        case incompatibleSchema(found: Int, supported: Int)
        case sqliteError(String)

        public var errorDescription: String? {
            switch self {
            case .missingSource:
                return "No DigUp index was found to import."
            case .sameDirectory:
                return "The source and destination index folders are the same."
            case .incompatibleSchema(let found, let supported):
                return "This DigUp index uses a newer format (schema \(found)); this version of Truffly supports up to schema \(supported)."
            case .sqliteError(let message):
                return "Could not copy the DigUp index: \(message)"
            }
        }
    }

    /// Default macOS DigUp index folder (`~/Library/Application Support/DigUp/index.noindex`).
    public static var defaultDigUpIndexDirectory: URL {
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DigUp/index.noindex")
        #else
        return AppPaths.defaultIndex.deletingLastPathComponent().appendingPathComponent("DigUp/index")
        #endif
    }

    /// Checks whether a DigUp index exists at `sourceDirectory` and differs from `targetDirectory`.
    /// Never modifies any file in `sourceDirectory`.
    public static func detect(
        sourceDirectory: URL = defaultDigUpIndexDirectory,
        targetDirectory: URL = AppPaths.defaultIndex,
        readDefaults: Bool = true
    ) -> Source? {
        let fm = FileManager.default
        let sourceDir = sourceDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let targetDir = targetDirectory.standardizedFileURL.resolvingSymlinksInPath()
        guard sourceDir != targetDir else { return nil }

        let indexFile = sourceDir.appendingPathComponent("index.sqlite")
        guard fm.fileExists(atPath: indexFile.path) else { return nil }
        guard let version = try? readSchemaVersion(of: indexFile) else { return nil }

        let codeFile = sourceDir.appendingPathComponent("code.sqlite")
        let costsFile = sourceDir.appendingPathComponent("costs.json")
        var roots: [URL] = []
        var excluded: [URL] = []
        #if os(macOS)
        if readDefaults, let defaults = UserDefaults(suiteName: digUpDefaultsDomain) {
            roots = (defaults.stringArray(forKey: "roots") ?? [])
                .filter { !$0.isEmpty }
                .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            excluded = (defaults.stringArray(forKey: "excludedFolders") ?? [])
                .filter { !$0.isEmpty }
                .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        }
        #endif

        return Source(
            indexDirectory: sourceDir,
            indexFile: indexFile,
            sizeBytes: IndexStore.size(of: indexFile),
            schemaVersion: version,
            codeIndexFile: fm.fileExists(atPath: codeFile.path) ? codeFile : nil,
            costsFile: fm.fileExists(atPath: costsFile.path) ? costsFile : nil,
            roots: roots,
            excludedFolders: excluded
        )
    }

    /// Safely snapshots `source`'s SQLite database(s) into `targetDirectory` using SQLite's online backup API.
    /// Safe even if DigUp is currently open in WAL mode. Leaves `source` completely untouched.
    public static func copyIndex(from source: Source, to targetDirectory: URL) throws {
        let fm = FileManager.default
        let sourceDir = source.indexDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let targetDir = targetDirectory.standardizedFileURL.resolvingSymlinksInPath()
        guard sourceDir != targetDir else { throw ImportError.sameDirectory }
        guard fm.fileExists(atPath: source.indexFile.path) else { throw ImportError.missingSource }
        guard source.isCompatible else {
            throw ImportError.incompatibleSchema(found: source.schemaVersion, supported: Int(IndexStore.schemaVersion))
        }

        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        try backupReplace(from: source.indexFile, to: targetDir.appendingPathComponent("index.sqlite"))
        if let codeFile = source.codeIndexFile, fm.fileExists(atPath: codeFile.path) {
            try? backupReplace(from: codeFile, to: targetDir.appendingPathComponent("code.sqlite"))
        }
        if let costsFile = source.costsFile, fm.fileExists(atPath: costsFile.path) {
            let destCosts = targetDir.appendingPathComponent("costs.json")
            if !fm.fileExists(atPath: destCosts.path) {
                try? fm.copyItem(at: costsFile, to: destCosts)
            }
        }
    }

    private static func readSchemaVersion(of file: URL) throws -> Int {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { if let db { sqlite3_close(db) } }
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open \(file.path)"
            throw ImportError.sqliteError(message)
        }
        sqlite3_busy_timeout(db, 2000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK else {
            throw ImportError.sqliteError(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw ImportError.sqliteError("could not read PRAGMA user_version")
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private static func backupReplace(from sourceFile: URL, to destinationFile: URL) throws {
        let fm = FileManager.default
        let tempFile = destinationFile.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationFile.lastPathComponent).import-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempFile) }

        var src: OpaquePointer?
        guard sqlite3_open_v2(sourceFile.path, &src, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let src else {
            let msg = src.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open source"
            if let src { sqlite3_close(src) }
            throw ImportError.sqliteError(msg)
        }
        defer { sqlite3_close(src) }
        sqlite3_busy_timeout(src, 5000)

        var dst: OpaquePointer?
        guard sqlite3_open_v2(tempFile.path, &dst, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let dst else {
            let msg = dst.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot create destination"
            if let dst { sqlite3_close(dst) }
            throw ImportError.sqliteError(msg)
        }
        defer { sqlite3_close(dst) }

        guard let backup = sqlite3_backup_init(dst, "main", src, "main") else {
            throw ImportError.sqliteError(String(cString: sqlite3_errmsg(dst)))
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else {
            throw ImportError.sqliteError(String(cString: sqlite3_errmsg(dst)))
        }

        // Remove any stale WAL/SHM sidecars before swapping in the clean standalone backup.
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: destinationFile.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try? fm.removeItem(at: sidecar)
            }
        }
        if fm.fileExists(atPath: destinationFile.path) {
            _ = try fm.replaceItemAt(destinationFile, withItemAt: tempFile)
        } else {
            try fm.moveItem(at: tempFile, to: destinationFile)
        }
    }
}
