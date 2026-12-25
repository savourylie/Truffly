#if os(macOS)
import Foundation

/// Disposable per-index previews. Only the explicit Settings switch creates the opt-in marker.
/// Each caller owns its connection on a single queue.
public final class CloudThumbnails {
    private let db: Database
    private let directory: URL
    private static func marker(_ directory: URL) -> URL {
        directory.appendingPathComponent("keep-cloud-thumbnails")
    }

    public static func enabled(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: marker(directory).path)
    }

    public static func enable(_ on: Bool, in directory: URL) throws {
        if on {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: marker(directory), options: .atomic)
        } else if enabled(in: directory) {
            try FileManager.default.removeItem(at: marker(directory))
        }
    }

    public init(directory: URL) throws {
        self.directory = directory
        db = try Database(path: directory.appendingPathComponent("thumbnails.sqlite").path)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS previews(
                path TEXT PRIMARY KEY, device INTEGER, inode INTEGER, size INTEGER, mtime REAL, jpeg BLOB
            )
            """)
    }

    public func clear() throws {
        try db.execute("DELETE FROM previews; VACUUM")
    }

    static func pruneIfPresent(in directory: URL) {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("thumbnails.sqlite").path)
        else { return }
        try? CloudThumbnails(directory: directory).prune()
    }

    private func prune() throws {
        try db.run("ATTACH DATABASE ? AS idx", [.text(directory.appendingPathComponent(IndexStore.mainFile).path)])
        defer { try? db.execute("DETACH DATABASE idx") }
        try db.execute("""
            DELETE FROM previews AS p WHERE NOT EXISTS (
                SELECT 1 FROM idx.files f WHERE f.path=p.path AND f.device=p.device
                AND f.inode=p.inode AND f.size=p.size AND f.mtime=p.mtime)
            """)
    }

    private static func key(_ path: String, _ info: FileInfo) -> [SQLValue] {
        [.text(path), .int(Int64(bitPattern: info.device)), .int(Int64(bitPattern: info.inode)),
         .int(info.size), .double(info.mtime)]
    }

    public func data(for path: String) throws -> Data? {
        guard Self.enabled(in: directory), let info = FileSystem.info(of: path), info.isRegular else { return nil }
        var result: Data?
        try db.query("SELECT jpeg FROM previews WHERE path=? AND device=? AND inode=? AND size=? AND mtime=?",
                     Self.key(path, info)) { result = $0.blob(0) }
        return result
    }

    private static func matches(_ file: FileRecord, _ current: FileInfo? = nil) -> Bool {
        guard let info = current ?? FileSystem.info(of: file.path) else { return false }
        return info.isRegular && info.device == file.device && info.inode == file.inode
            && info.size == file.size && info.mtime == file.mtime
    }

    @discardableResult
    func save(_ data: Data, for file: FileRecord) throws -> Bool {
        guard let info = FileSystem.info(of: file.path), Self.matches(file, info), Self.enabled(in: directory) else { return false }
        try db.run("INSERT OR REPLACE INTO previews VALUES(?,?,?,?,?,?)", Self.key(file.path, info) + [.blob(data)])
        return true
    }

    static func videoPreview(_ source: URL, folder: URL) async throws -> Data? {
        let frames = try await VideoExtractor.keyframes(of: source, every: 1, maxPixel: 256, maxFrames: 1, to: folder)
        guard let frame = frames.frames.first else { return nil }
        let output = URL(fileURLWithPath: frame.path)
        defer { try? FileManager.default.removeItem(at: output) }
        return try Data(contentsOf: output)
    }

    static func jpeg(_ source: URL, kind: FileKind, folder: URL) throws -> Data? {
        let output: URL
        switch kind {
        case .pdf:
            output = folder.appendingPathComponent("cover.jpg")
            try PDFExtractor.renderPage(1, of: source, pixels: 256, to: output)
        case .video:
            return try runBlocking { try await Self.videoPreview(source, folder: folder) }
        default:
            let image = try ImageExtractor.prepare(source, maxPixel: 256, minSide: 0, to: folder, png: false)
            output = URL(fileURLWithPath: image.path)
        }
        defer { try? FileManager.default.removeItem(at: output) }
        return try Data(contentsOf: output)
    }

    public struct Estimate: Sendable {
        public fileprivate(set) var files = 0
        public fileprivate(set) var bytes: Int64 = 0
    }

    /// Sum logical file sizes without materializing placeholders. Retries can add traffic.
    public func estimate(roots: [String], excluded: [String] = [], excludedTypes: [String] = []) throws -> Estimate {
        try estimate(roots: roots, excluded: excluded, excludedTypes: excludedTypes, reader: CloudReader())
    }

    func estimate(roots: [String], excluded: [String] = [], excludedTypes: [String] = [],
                  reader: CloudReader) throws -> Estimate {
        var result = Estimate()
        try scan(roots, excluded, excludedTypes, reader) { files in
            result.files += files.count
            for file in files { result.bytes += file.size }
        }
        return result
    }

    /// Recheck eligibility at fill time. Keep only one page in memory, even for large libraries.
    private func scan(_ roots: [String], _ excluded: [String], _ excludedTypes: [String],
                      _ reader: CloudReader, visit: ([FileRecord]) throws -> Void) throws {
        let store = try IndexStore(directory: directory)
        let folders = roots.flatMap { [$0, FolderSelection.realPath($0)] }
        let skipped = excluded.flatMap { [$0, FolderSelection.realPath($0)] }
        let types = Set(excludedTypes)
        var last: Int64 = 0
        // Don't hold a read transaction across network calls or load a whole library into RAM.
        while !Task.isCancelled && Self.enabled(in: directory) {
            var batch: [FileRecord] = []
            try store.db.query("""
                SELECT \(IndexStore.fileColumns) FROM files WHERE id>? AND +state='done'
                AND +kind IN ('image','screenshot','video','pdf') AND size<=? ORDER BY id LIMIT 256
                """, [.int(last), .int(IndexOptions().maxCloudBytes)]) { batch.append(IndexStore.record($0)) }
            guard let end = batch.last else { break }
            last = end.id
            var missing: [FileRecord] = []
            for file in batch {
                if Task.isCancelled || !Self.enabled(in: directory) { throw CancellationError() }
                guard FolderSelection.isSearched(file.path, folders: folders, skipped: skipped),
                      !types.contains((file.path as NSString).pathExtension.lowercased()),
                      Self.matches(file), reader.access.isDataless(file.path),
                      try data(for: file.path) == nil else { continue }
                missing.append(file)
            }
            if !missing.isEmpty { try visit(missing) }
        }
        try Task.checkCancellation()
    }

    /// Only user-requested backfill reads placeholders. Never run the embedding model or change index state.
    public func fill(roots: [String], excluded: [String] = [], excludedTypes: [String] = [],
                     activity: @escaping (String, String) -> Void, progress: (Int) -> Void) throws -> Int {
        try fill(roots: roots, excluded: excluded, excludedTypes: excludedTypes, reader: CloudReader(),
                 activity: activity, progress: progress)
    }

    func fill(roots: [String], excluded: [String] = [], excludedTypes: [String] = [], reader: CloudReader,
              activity: @escaping (String, String) -> Void, progress: (Int) -> Void) throws -> Int {
        reader.report = activity
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            reader.finishPass()
            try? FileManager.default.removeItem(at: folder)
        }
        var count = 0
        var retry: [FileRecord] = []
        var failed = 0
        var consecutiveFailures = 0
        func process(_ missing: [FileRecord], with reader: CloudReader, retrying: Bool) throws {
            // Share the indexer's bounded download window. Decode and write on this
            // thread so the scratch folder and the SQLite connection stay serial.
            try reader.readImages(missing) { index, result in
                guard !Task.isCancelled, Self.enabled(in: directory) else { throw CancellationError() }
                switch result {
                case .failed(let reason):
                    if retrying { failed += 1 } else { retry.append(missing[index]) }
                    consecutiveFailures += 1
                    // Skip isolated provider errors but stop hammering an offline drive.
                    if consecutiveFailures >= 12 {
                        throw Database.Failure(message: "Saved \(count) thumbnails. Stopped after 12 consecutive failures (\(reason)).")
                    }
                    return
                case .local(ours: false): return
                case .local(ours: true): consecutiveFailures = 0
                }
                let file = missing[index]
                guard Self.matches(file), let bytes = try? autoreleasepool(invoking: {
                    try Self.jpeg(URL(fileURLWithPath: file.path), kind: file.kind, folder: folder)
                }), try save(bytes, for: file) else { return }
                count += 1
                progress(count)
                if Task.isCancelled { throw CancellationError() }
            }
        }

        do {
            try scan(roots, excluded, excludedTypes, reader) { missing in
                try process(missing, with: reader, retrying: false)
            }
        } catch is CancellationError { return count }
        if !retry.isEmpty && !Task.isCancelled && Self.enabled(in: directory) {
            reader.drainImages()
            let second = CloudReader(retrying: true)
            second.access = reader.access
            second.report = activity
            defer { second.finishPass() }
            consecutiveFailures = 0
            for start in stride(from: 0, to: retry.count, by: 256) {
                if Task.isCancelled || !Self.enabled(in: directory) { return count }
                let remaining = try retry[start...].prefix(256).filter { file in
                    guard Self.matches(file), second.access.isDataless(file.path) else { return false }
                    return try data(for: file.path) == nil
                }
                do { try process(remaining, with: second, retrying: true) }
                catch is CancellationError { return count }
            }
        }
        if failed > 0 && !Task.isCancelled {
            throw Database.Failure(message: "Saved \(count) thumbnails. Could not download \(failed) files. Run again to retry.")
        }
        return count
    }
}
#endif
