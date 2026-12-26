import Foundation

public enum IndexerError: Error, CustomStringConvertible {
    case fingerprintMismatch(index: String, now: String)

    public var description: String {
        switch self {
        case .fingerprintMismatch(let index, let now):
            "this index was built with different settings or model:\n  index: \(index)\n  now:   \(now)\n"
                + "re-run with --reindex (vectors from different settings can't be compared)"
        }
    }
}

/// The calls reading a file that's only in the cloud needs: download it, then make it a placeholder again.
protocol CloudFileAccess: Sendable {
    func isDataless(_ path: String) -> Bool
    func download(_ path: String, timeout: TimeInterval) -> Bool
    func evict(_ path: String) -> Bool
}

/// The platform's own calls (`Files+Apple`: iCloud Drive and File Providers; elsewhere downloading is off, so this
/// is never reached).
struct SystemCloudFiles: CloudFileAccess {
    func isDataless(_ path: String) -> Bool { FileSystem.info(of: path)?.dataless ?? false }
    func download(_ path: String, timeout: TimeInterval) -> Bool { FileSystem.download(path, timeout: timeout) }
    func evict(_ path: String) -> Bool { FileSystem.evict(path) }
}

/// `IndexOptions.fetchCloud`'s reading half: a placeholder is downloaded just before it's read, and made a placeholder
/// again once the reader has what it needs, so the disk ends up as full as it was. What was downloaded by someone else
/// (the user opened it) is left alone. Back off on repeated failures without failing unrelated files.
final class CloudReader: @unchecked Sendable {
    enum Ready: Sendable {
        case local(ours: Bool)
        case failed(String)
    }

    var access: any CloudFileAccess = SystemCloudFiles()
    /// Told about each download and eviction ("downloading", "downloaded", "evicted", "failed"): the app's folder
    /// watcher ignores those paths (a download isn't a change to index).
    var report: ((String, String) -> Void)?
    private let lock = NSLock()
    private var successes = 0
    private var failures = 0
    private var stopping = false
    private let ceiling: Int
    private let slowAfter: TimeInterval

    init(retrying: Bool = false, slowAfter: TimeInterval = 15) {
        ceiling = retrying ? 2 : 12
        self.slowAfter = slowAfter
        downloads.maxConcurrentOperationCount = min(4, ceiling)
    }

    static func timeout(for size: Int64) -> TimeInterval {
        min(600, 120 + Double(size) / (256 * 1024))
    }

    private func slowDown(from initial: Int) {
        lock.withLock {
            successes = 0
            downloads.maxConcurrentOperationCount = min(concurrency, max(min(4, ceiling), initial / 2))
        }
    }

    var concurrency: Int { downloads.maxConcurrentOperationCount }

    // Increase by two after a healthy window. Halve on pressure and slow repeated
    // failures without turning an offline interval into thousands of failed rows.
    private func record(success: Bool, slow: Bool = false) {
        lock.withLock {
            if success {
                failures = 0
                if slow { successes = 0; return }
                successes += 1
                if successes >= concurrency {
                    downloads.maxConcurrentOperationCount = min(ceiling, concurrency + 2)
                    successes = 0
                }
            } else {
                successes = 0
                failures += 1
                downloads.maxConcurrentOperationCount = max(min(4, ceiling), concurrency / 2)
            }
        }
    }

    var backoff: TimeInterval {
        lock.withLock { failures < 3 ? 0 : Double(1 << min(3, failures - 3)) }
    }

    private let eventLock = NSLock()

    private func notify(_ path: String, _ state: String) {
        eventLock.withLock { report?(path, state) }
    }

    // During image batches only the eviction queue touches deferred and lastRetry.
    // Other file kinds and finishPass drain that queue before using them directly.
    private struct Download {
        let path: String
        let info: FileInfo

        var unchanged: Bool {
            guard let now = FileSystem.info(of: path) else { return false }
            return now.isRegular && now.device == info.device && now.inode == info.inode
                && now.size == info.size && now.mtime == info.mtime
        }
    }
    private var held: Download?
    private var deferred: [String: Download] = [:]
    private var lastRetry = Date.distantPast

    /// Downloads `path` when it's a placeholder. `.local(ours:)`: ready to read; `ours` says this call downloaded it,
    /// so it's this reader's to evict again. `.failed`: a reason fit for the file's detail (it starts with
    /// "in the cloud:", which the next sync looks for).
    func materialize(_ path: String, size: Int64) -> Ready {
        guard access.isDataless(path) else { return .local(ours: false) }
        let delay = backoff
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        let timeout = Self.timeout(for: size)
        let started = Date()
        // Retry one short-lived error within the original watchdog allowance. If the
        // provider finished outside our call, don't claim a now-local copy as ours.
        for attempt in 0...1 {
            if lock.withLock({ stopping }) { return .failed("in the cloud: stopped") }
            guard access.isDataless(path) else { return .local(ours: false) }
            let remaining = timeout - Date().timeIntervalSince(started)
            guard remaining > 0 else { break }
            if attempt == 0 { notify(path, "downloading") }
            // Slow a stalled window while reads are still blocked. Allow for transfer
            // time on large files. A slow success should not immediately ramp back up.
            let deadline = DispatchTime.now() + min(60, slowAfter + Double(size) / 2_097_152)
            let initial = concurrency
            let alarm = DispatchWorkItem { [weak self] in self?.slowDown(from: initial) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline, execute: alarm)
            let downloaded = access.download(path, timeout: remaining)
            alarm.cancel()
            if downloaded {
                let slow = DispatchTime.now() >= deadline
                // The utility queue may have been saturated when the timer was due.
                if slow { slowDown(from: initial) }
                record(success: true, slow: slow)
                notify(path, "downloaded")
                return .local(ours: true)
            }
            record(success: false)
            if attempt == 0 && Date().timeIntervalSince(started) < 5 {
                Thread.sleep(forTimeInterval: 0.25)
            } else { break }
        }
        notify(path, "failed")
        let took = Date().timeIntervalSince(started)
        return .failed(took >= timeout - 1 ? "in the cloud: download timed out" : "in the cloud: download failed")
    }

    // One producer, one consumer. The signal publishes the result before the reader decodes it.
    private final class Ticket: @unchecked Sendable {
        private let ready = DispatchSemaphore(value: 0)
        private var result: Ready?

        private(set) var downloaded: Download?

        func publish(_ value: Ready, path: String) {
            if case .local(ours: true) = value, let info = FileSystem.info(of: path) {
                downloaded = Download(path: path, info: info)
            }
            result = value
            ready.signal()
        }

        func take() -> Ready {
            ready.wait()
            return result!
        }
    }

    private let downloads: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .utility
        return queue
    }()
    private let evictions = DispatchQueue(label: "DigUp.evict", qos: .utility)

    // Include queued downloads, decoded files awaiting eviction and failed evictions.
    // A file larger than the prefetch budget runs alone, up to the crawl's per-file cap.
    private var reserved: [String: Int64] = [:]

    private func reserve(_ file: FileRecord, maxFiles: Int, maxBytes: Int64) -> Bool {
        lock.withLock {
            guard reserved[file.path] == nil, reserved.count < maxFiles,
                  reserved.isEmpty || file.size <= maxBytes - reserved.values.reduce(0, +) else { return false }
            reserved[file.path] = file.size
            return true
        }
    }

    private func release(_ path: String) {
        lock.withLock { reserved[path] = nil }
    }

    func drainImages() {
        evictions.sync {}
    }

    // Owned by the serial preparation queue. Keep the current batch and the next
    // two in flight, including the files whose asynchronous eviction is pending.
    private var prefetched: [String: Ticket] = [:]

    private func schedule(_ file: FileRecord, maxFiles: Int, maxBytes: Int64) -> Bool {
        guard prefetched[file.path] == nil, access.isDataless(file.path) else { return true }
        guard reserve(file, maxFiles: maxFiles, maxBytes: maxBytes) else { return false }
        let ticket = Ticket()
        prefetched[file.path] = ticket
        downloads.addOperation { [self] in
            if lock.withLock({ stopping }) {
                ticket.publish(.failed("in the cloud: stopped"), path: file.path)
            } else {
                ticket.publish(materialize(file.path, size: file.size), path: file.path)
            }
        }
        return true
    }

    private func cleanUp(_ path: String, ticket: Ticket) {
        guard let file = ticket.downloaded else {
            release(path)
            return
        }
        evictions.async { [self] in
            if file.unchanged && !access.isDataless(path) { evict(path) }
            if deferred[path] == nil { release(path) }
        }
    }

    /// Issue requests in order so a later job can never reserve space needed by an
    /// earlier one. Consume in model order, even if the network completes out of order.
    func readImages(_ files: [FileRecord], following: [FileRecord] = [],
                    maxFiles: Int = 24, maxBytes: Int64 = 256 << 20,
                    consume: (Int, Ready) throws -> Void) throws {
        let window = files + following
        var next = 0
        for (index, file) in files.enumerated() {
            while next < window.count && schedule(window[next], maxFiles: maxFiles, maxBytes: maxBytes) {
                next += 1
            }
            if index == next {
                evictions.sync { retryEvictions() }
                next += 1
                guard schedule(file, maxFiles: maxFiles, maxBytes: maxBytes) else {
                    try consume(index, .failed("in the cloud: waiting for free download space"))
                    continue
                }
            }
            guard let ticket = prefetched.removeValue(forKey: file.path) else {
                try consume(index, .local(ours: false))
                continue
            }
            let result = ticket.take()
            defer { cleanUp(file.path, ticket: ticket) }
            try consume(index, result)
        }
        evictions.async { [self] in retryEvictions() }
    }

    func stopPrefetching() {
        lock.withLock { stopping = true }
    }

    func evict(_ path: String) {
        if access.evict(path) {
            notify(path, "evicted")
        } else if let info = FileSystem.info(of: path) {
            deferred[path] = Download(path: path, info: info)
            notify(path, "evict deferred")
        } else {
            notify(path, "evict failed")
        }
    }

    func finishRead(_ path: String, keepForSteps: Bool) {
        guard keepForSteps, let info = FileSystem.info(of: path) else { return evict(path) }
        held = Download(path: path, info: info)
    }

    func releaseHeld(unless next: String? = nil) {
        guard let file = held, file.path != next else { return }
        held = nil
        if file.unchanged && !access.isDataless(file.path) { evict(file.path) }
    }

    func retryEvictions(force: Bool = false) {
        // Avoid hammering a busy provider for every job in a large folder.
        guard !deferred.isEmpty, force || Date().timeIntervalSince(lastRetry) >= 1 else { return }
        lastRetry = Date()
        for (path, file) in deferred {
            if !file.unchanged || access.isDataless(path) {
                deferred[path] = nil
                release(path)
            } else if access.evict(path) {
                deferred[path] = nil
                release(path)
                notify(path, "evicted")
            }
        }
    }

    func finishPass() {
        stopPrefetching()
        for (path, ticket) in prefetched {
            _ = ticket.take()
            cleanUp(path, ticket: ticket)
        }
        prefetched.removeAll()
        drainImages()
        lock.withLock { stopping = false }
        releaseHeld()
        // Give other readers time to close, even for a single-file pass. Never carry ownership
        // into another pass where the user may have explicitly requested a local copy.
        for delay in [0.25, 1.0, 2.0] where !deferred.isEmpty {
            Thread.sleep(forTimeInterval: delay)
            retryEvictions(force: true)
        }
        for path in deferred.keys { notify(path, "evict failed") }
        deferred.removeAll()
        lock.withLock { reserved.removeAll() }
    }
}

/// Keeps the index in step with the chosen folders, then extracts and embeds whatever is pending.
///
/// Model work goes to an `Embedder` (made on first use, freed by `closeWorker`). Extraction (ImageIO, Vision, PDFKit,
/// AVFoundation) runs on a second thread one batch ahead, so reading files and embedding them overlap (see `run`).
public final class Indexer {
    public struct SyncSummary: Sendable {
        public var added = 0, changed = 0, moved = 0, removed = 0, unchanged = 0
        /// Files whose download from the cloud failed last time, tried again by this sync (unchanged on disk).
        public var retried = 0
        public var crawl: CrawlReport
        /// Files this sync queued for embedding (new or changed), so a watcher can index exactly those first.
        public var queued: [Int64] = []
    }

    public struct Event: Sendable {
        public let done: Int
        public let total: Int
        public let path: String
        public let kind: FileKind
        public let state: String
        public let seconds: Double
        public let note: String?
    }

    let store: IndexStore
    let options: IndexOptions
    private let makeEmbedder: () throws -> any Embedder
    private var worker: (any Embedder)?
    private let scratch: URL

    /// When set, an index built with another model or other settings is emptied and embedded again (the app: a new
    /// version may bring a new model), and this hears about it. When nil, indexing stops with `fingerprintMismatch`.
    public var resetOnModelChange: ((_ indexed: String, _ now: String) -> Void)?

    /// The vector source of the embedders `makeEmbedder` makes, when it's known without starting one (llama.cpp's is):
    /// then `checkModel()` can notice a new model before anything needs embedding.
    public var embedderSource: String?
    /// The index folder, where what indexing costs on this Mac is kept (`MeasuredCosts`) for estimates. Unset: nothing
    /// is kept.
    public var costsFolder: URL?
    private var measured = MeasuredCosts()

    /// Reading files only in the cloud (`IndexOptions.fetchCloud`): downloads them first, evicts them after.
    let cloud = CloudReader()
    #if os(macOS)
    private var thumbnails: CloudThumbnails?
    #endif
    /// Reports each cloud download and eviction (path, state), for the app's watcher to ignore those paths.
    public var onCloud: ((String, String) -> Void)? {
        didSet { cloud.report = onCloud }
    }

    public init(store: IndexStore, options: IndexOptions, makeEmbedder: @escaping () throws -> any Embedder) throws {
        self.store = store
        self.options = options
        self.makeEmbedder = makeEmbedder
        // One folder per process ($TMPDIR/DigUp-<pid>, which the helper clears up after a process that died), and one
        // in it per indexer: the helper runs two (the main index and the code index), and each clears its own away.
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUp-\(ProcessInfo.processInfo.processIdentifier)")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    deinit {
        worker?.close()
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Frees the embedding model (about 1 GB) until the next file needs it.
    public func closeWorker() {
        worker?.close()
        worker = nil
    }

    /// Stops the worker and removes the scratch folder, for a process that's about to exit (deinit won't run then).
    public func finish() {
        closeWorker()
        try? FileManager.default.removeItem(at: scratch)
    }

    public var workerIsRunning: Bool { worker != nil }

    // MARK: Sync

    /// Crawls `roots` and reconciles the index: new files are queued, changed ones re-queued, moved ones re-pathed
    /// (no re-embedding), and files that are gone or newly excluded are removed.
    public func sync(_ roots: [URL], progress: ((CrawlProgress) -> Void)? = nil) throws -> SyncSummary {
        let crawl = Crawler.crawl(roots, options: options, progress: progress)
        return try reconcile(crawl, roots: roots)
    }

    /// Lightweight metadata kept only for indexed rows absent from the current crawl (move targets or deletions).
    private struct UnmatchedRow {
        let id: Int64
        let size: Int64
        let mtime: Double
        let inode: UInt64
        let device: UInt64
        let canDelete: Bool
        var moved = false
    }

    /// Reconciles `crawl` against the database via a sorted merge scan over the UNIQUE `path` index, avoiding
    /// simultaneously holding `existing`, `byPath`, `byInode`, and `seen` in memory on large libraries.
    /// `crawl.candidates` paths must be unique (guaranteed by `Crawler.crawl`).
    func reconcile(_ crawl: CrawlReport, roots: [URL]) throws -> SyncSummary {
        let candidates = crawl.candidates
        let rootPaths = roots.map { $0.standardizedFileURL.path }
        // A root that went away while it was being walked (a drive ejected mid-crawl) looked emptier than it is:
        // keep its rows rather than take that for "deleted".
        let vanished = rootPaths
            .filter { !FileManager.default.fileExists(atPath: $0) }
            .map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var summary = SyncSummary(crawl: crawl)

        try store.db.transaction {
            var toRequeue: [(id: Int64, candidateIndex: Int, isRetry: Bool)] = []
            var unmatchedCandidates: [Int] = []
            var unmatchedDB: [UnmatchedRow] = []

            // Scope the sorted index array so it is released before applying mutations and move/delete passes.
            do {
                var order = Array(candidates.indices)
                order.sort { Self.compareUTF8(candidates[$0].path, candidates[$1].path) < 0 }
                var nextCandidate = 0

                try store.forEachSyncEntry(under: rootPaths) { row in
                    while nextCandidate < order.count {
                        let candidateIndex = order[nextCandidate]
                        let file = candidates[candidateIndex]
                        let cmp = Self.compareUTF8(file.path, row.path)
                        if cmp < 0 {
                            unmatchedCandidates.append(candidateIndex)
                            nextCandidate += 1
                            continue
                        }
                        if cmp == 0 {
                            if row.size != file.size || abs(row.mtime - file.mtime) > 0.001 || row.kind != file.kind {
                                toRequeue.append((id: row.id, candidateIndex: candidateIndex, isRetry: false))
                            } else if row.retryCloud {
                                // A download that failed (offline, timed out) left the file as it was: try it again
                                // now, rather than wait for the file itself to change. (`fetchCloud` only.)
                                toRequeue.append((id: row.id, candidateIndex: candidateIndex, isRetry: true))
                            } else {
                                summary.unchanged += 1
                            }
                            nextCandidate += 1
                            return
                        }
                        break
                    }
                    let canDelete = vanished.isEmpty || !vanished.contains(where: { row.path.hasPrefix($0) })
                    if canDelete || !candidates.isEmpty {
                        unmatchedDB.append(UnmatchedRow(id: row.id, size: row.size, mtime: row.mtime,
                                                        inode: row.inode, device: row.device, canDelete: canDelete))
                    }
                }

                while nextCandidate < order.count {
                    unmatchedCandidates.append(order[nextCandidate])
                    nextCandidate += 1
                }
            }

            // Apply changed and retried rows first, then release `toRequeue` before sorting unmatched rows.
            for item in toRequeue {
                try store.requeue(item.id, as: candidates[item.candidateIndex])
                if item.isRetry {
                    summary.retried += 1
                } else {
                    summary.changed += 1
                }
                summary.queued.append(item.id)
            }
            toRequeue.removeAll(keepingCapacity: false)

            // Match unmatched candidates against unmatched indexed rows by (device, inode) without a String-keyed map.
            if !unmatchedCandidates.isEmpty {
                if !unmatchedDB.isEmpty {
                    unmatchedDB.sort { ($0.device, $0.inode) < ($1.device, $1.inode) }
                }
                for candidateIndex in unmatchedCandidates {
                    let file = candidates[candidateIndex]
                    if let match = Self.lastInodeIndex(device: file.device, inode: file.inode, in: unmatchedDB),
                       !unmatchedDB[match].moved, unmatchedDB[match].size == file.size,
                       abs(unmatchedDB[match].mtime - file.mtime) < 0.001 {
                        unmatchedDB[match].moved = true
                        try store.move(unmatchedDB[match].id, to: file.path)
                        summary.moved += 1
                    } else {
                        summary.queued.append(try store.insert(file))
                        summary.added += 1
                    }
                }
                unmatchedCandidates.removeAll(keepingCapacity: false)
            }

            for row in unmatchedDB where !row.moved && row.canDelete {
                try store.delete(row.id)
                summary.removed += 1
            }
            unmatchedDB.removeAll(keepingCapacity: false)
        }
        #if os(macOS)
        if !options.code, summary.removed + summary.changed + summary.moved > 0 {
            CloudThumbnails.pruneIfPresent(in: store.directory)
        }
        #endif
        return summary
    }

    /// Compares two strings by raw UTF-8 bytes, matching SQLite's `BINARY` collation (`ORDER BY path`).
    private static func compareUTF8(_ lhs: String, _ rhs: String) -> Int {
        if let result = lhs.utf8.withContiguousStorageIfAvailable({ a in
            rhs.utf8.withContiguousStorageIfAvailable { b in
                let shared = min(a.count, b.count)
                for i in 0..<shared where a[i] != b[i] {
                    return a[i] < b[i] ? -1 : 1
                }
                return a.count < b.count ? -1 : (a.count > b.count ? 1 : 0)
            }
        }), let cmp = result {
            return cmp
        }
        var a = lhs.utf8.makeIterator()
        var b = rhs.utf8.makeIterator()
        while true {
            switch (a.next(), b.next()) {
            case (nil, nil): return 0
            case (nil, _): return -1
            case (_, nil): return 1
            case let (x?, y?) where x != y: return x < y ? -1 : 1
            default: continue
            }
        }
    }

    /// Returns the last index in `rows` (sorted by `(device, inode)`) matching `(device, inode)`, or nil.
    private static func lastInodeIndex(device: UInt64, inode: UInt64, in rows: [UnmatchedRow]) -> Int? {
        var low = 0
        var high = rows.count
        while low < high {
            let mid = low + (high - low) / 2
            let row = rows[mid]
            if row.device < device || (row.device == device && row.inode <= inode) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let candidate = low - 1
        guard candidate >= 0, rows[candidate].device == device, rows[candidate].inode == inode else { return nil }
        return candidate
    }

    // MARK: Run

    /// Processes pending files, screenshots first, newest first (`only`: just these files). Long PDFs and documents get
    /// their first step (`IndexOptions.pdfStep` pages, `docStep` chunks) and stay `partial` for `finishLongFiles`.
    /// Per-file problems are recorded on the file; a dead worker or a settings mismatch stops the run (pending files stay
    /// pending, so the next run resumes). `shouldStop` is asked between batches: pausing, or new files that should go
    /// first.
    @discardableResult
    public func run(limit: Int? = nil, only ids: Set<Int64>? = nil, shouldStop: () -> Bool = { false },
                    batchDelayMs: () -> Int = { 0 }, onEvent: (Event) -> Void = { _ in }) throws -> [String: Int] {
        // Explicit ID sets (new-file bursts) stay small; full backfills stream in pages so large libraries don't keep
        // hundreds of thousands of `FileRecord` paths resident in memory at once.
        if let ids {
            let queue = try store.pending(limit: limit, only: ids)
            var states: [String: Int] = [:]
            var done = 0
            try process(Self.batches(queue).map { Job(files: $0) }, shouldStop: shouldStop,
                        batchDelayMs: batchDelayMs) { _, job, results, seconds in
                for (offset, file) in job.files.enumerated() {
                    let (state, note) = results[offset]
                    states[state, default: 0] += 1
                    onEvent(Event(done: done + offset + 1, total: queue.count, path: file.path, kind: file.kind,
                                  state: state, seconds: seconds, note: note))
                }
                done += job.files.count
            }
            return states
        }
        let pageSize = 512
        let pendingTotal = try store.pendingCount()
        let total = limit.map { min(pendingTotal, $0) } ?? pendingTotal
        var states: [String: Int] = [:]
        var done = 0
        while done < total, !shouldStop() {
            let take = min(pageSize, total - done)
            let page = try store.pending(limit: take)
            guard !page.isEmpty else { break }
            let before = done
            try process(Self.batches(page).map { Job(files: $0) }, shouldStop: shouldStop,
                        batchDelayMs: batchDelayMs) { _, job, results, seconds in
                for (offset, file) in job.files.enumerated() {
                    let (state, note) = results[offset]
                    states[state, default: 0] += 1
                    onEvent(Event(done: done + offset + 1, total: total, path: file.path, kind: file.kind,
                                  state: state, seconds: seconds, note: note))
                }
                done += job.files.count
            }
            if done == before { break }
        }
        return states
    }

    /// One step of the later pass: how far it has got (`done` of the `total` pages and chunks it set out to read, in
    /// `files` files), and the file it just read more of.
    public struct Step: Sendable {
        public let done: Int
        public let total: Int
        public let files: Int        // long files not finished yet, this one included until its last step
        public let path: String
        public let kind: FileKind
        public let state: String     // "partial" until the file's last step, then "done"
        public let seconds: Double
        public let note: String?
    }

    /// The later pass: reads the rest of long PDFs and documents (`partial` after their first step), in indexing order,
    /// a step at a time. Each step is saved as one transaction, so stopping between steps (pausing, new files going
    /// first) loses nothing, and the next pass goes on from there. It runs once nothing is pending: a book's last
    /// pages matter less than everything else's first ones, and they take a while (0.04–0.2 s a page, 2026-10-09).
    @discardableResult
    public func finishLongFiles(shouldStop: () -> Bool = { false }, batchDelayMs: () -> Int = { 0 },
                                onStep: (Step) -> Void = { _ in }) throws
        -> [String: Int] {
        var jobs: [Job] = []
        for file in try store.unfinished() {
            let info = try store.info(of: file.id)
            let size = file.kind == .pdf ? options.pdfStep : options.docStep
            // Where it stopped (after the last page or chunk stored, should its info not say; nothing stored: the start).
            var start = try info["read_to"].flatMap(Int.init) ?? store.lastPlace(of: file.id) ?? 0
            // At least one step, which settles a file whose length was only guessed (documents cut before schema 5).
            let end = max(info["read_end"].flatMap(Int.init) ?? 0, start + 1)
            while start < end {
                jobs.append(Job(files: [file], step: start..<min(start + size, end)))
                start += size
            }
        }
        // Progress counts pages and chunks: what's read once each job is through.
        var through: [Int] = []
        for job in jobs { through.append((through.last ?? 0) + (job.step?.count ?? 0)) }
        var files = Set(jobs.map { $0.files[0].id }).count
        var states: [String: Int] = [:]
        var finished = Set<Int64>()
        try process(jobs, shouldStop: shouldStop, batchDelayMs: batchDelayMs) { index, job, results, seconds in
            let file = job.files[0]
            let (state, note) = results[0]
            if state != "partial", finished.insert(file.id).inserted {
                states[state, default: 0] += 1
                files -= 1
            }
            onStep(Step(done: through[index], total: through.last ?? 0, files: files, path: file.path, kind: file.kind,
                        state: state, seconds: seconds, note: note))
        } skip: { job in
            // Finished sooner than its steps said: a document whose length was guessed, or a file that went unreadable.
            finished.contains(job.files[0].id)
        }
        return states
    }

    /// Runs `jobs` in order until `shouldStop` (asked between jobs), passing each one's results to `committed` (with
    /// its place in `jobs`). Jobs that `skip` turns down when their turn comes are left out.
    ///
    /// Two stages overlap: while the model embeds one job, the next one is read and decoded on another thread
    /// (images scaled, screenshots OCR'd, PDF pages rendered, audio and video decoded). OCR alone is ~0.24 s per Retina
    /// screenshot, about as long as embedding it.
    private func process(_ jobs: [Job], shouldStop: () -> Bool, batchDelayMs: () -> Int = { 0 },
                         committed: (Int, Job, [(String, String?)], Double) -> Void,
                         skip: (Job) -> Bool = { _ in false }) throws {
        func enqueue(_ index: Int) -> PendingBatch {
            let job = jobs[index]
            var following: [FileRecord] = []
            if options.fetchCloud && job.isImageBatch {
                for later in jobs.dropFirst(index + 1).prefix(2) {
                    guard later.isImageBatch else { break }
                    following += later.files
                }
            }
            return prepare(job, following: following)
        }
        var ahead: PendingBatch?
        defer {
            // A job prepared for a run that stopped early: throw its files away.
            cloud.stopPrefetching()
            if let ahead { try? FileManager.default.removeItem(at: ahead.wait().folder) }
            cloud.finishPass()
            if let costsFolder, !measured.tallies.isEmpty {
                MeasuredCosts.merge(measured, into: costsFolder)
                measured = MeasuredCosts()
            }
        }
        for (index, job) in jobs.enumerated() {
            guard !shouldStop() else { break }
            let started = Date()
            let prepared = (ahead ?? enqueue(index)).wait()
            ahead = index + 1 < jobs.count ? enqueue(index + 1) : nil
            defer { try? FileManager.default.removeItem(at: prepared.folder) }
            guard !skip(job) else { continue }
            // The helper's and the CLI's main thread has no run loop to drain what Foundation autoreleases while a job
            // commits: without a pool per job it all stayed until the process exited (~30 KB a text chunk).
            let modelWasRunning = worker != nil
            let results = try autoreleasepool { try commit(prepared) }
            #if os(macOS)
            for (slot, bytes) in prepared.thumbnails where ["done", "partial"].contains(results[slot].0) {
                if thumbnails == nil { thumbnails = try? CloudThumbnails(directory: store.directory) }
                _ = try? thumbnails?.save(bytes, for: job.files[slot])
            }
            #endif
            let seconds = Date().timeIntervalSince(started)
            if modelWasRunning { measure(prepared, seconds: seconds) }   // else it's seconds of the model starting
            committed(index, job, results, seconds / Double(job.files.count))
            // Cooperative pacing between batches when the host signals search activity, warmth, or battery use.
            var remainingMs = min(ResourcePolicy.maxThrottleMs, max(0, batchDelayMs()))
            while remainingMs > 0 && !shouldStop() {
                let slice = min(remainingMs, 50)
                Thread.sleep(forTimeInterval: Double(slice) / 1000.0)
                remainingMs -= slice
            }
        }
    }

    /// What a job read and how long it took (its reading and its model's work, which overlap), for `MeasuredCosts`.
    private func measure(_ prepared: Prepared, seconds: Double) {
        switch prepared.payload {
        case .images(let screenshot, let ready):
            measured.add(screenshot ? "screenshot" : "image", units: Double(ready.count), seconds: seconds)
        case .pdf(let pages, _, _, _): measured.add("pdfPage", units: Double(pages.count), seconds: seconds)
        case .doc(let chunks, _, _, _):
            // Chunks with a vector: a data dump's go to keyword search only and take next to nothing, which isn't
            // what a chunk of prose costs (the estimate can't tell them apart from a file's size).
            let worded = chunks.filter(SearchText.hasProse).count
            if worded > 0 { measured.add("docChunk", units: Double(worded), seconds: seconds) }
        case .audio(_, let duration): measured.add("audioSecond", units: duration, seconds: seconds)
        case .video(_, _, let duration): measured.add("videoSecond", units: duration, seconds: seconds)
        case .code(let file): measured.add("codeStretch", units: Double(file.pieces.count), seconds: seconds)
        case .nothing: break
        }
    }

    /// Files read and embedded together (images 8 at a time, other files one by one), or one step of a long file
    /// (`step`: the pages of a PDF or the chunks of a document to read, from 0). The first step comes with the file.
    struct Job: Sendable {
        var isImageBatch: Bool { files[0].kind == .image || files[0].kind == .screenshot }
        let files: [FileRecord]
        var step: Range<Int>?
    }

    /// Images and screenshots go to the model 8 at a time; other files one by one.
    static func batches(_ queue: [FileRecord]) -> [[FileRecord]] {
        var batches: [[FileRecord]] = []
        var index = 0
        while index < queue.count {
            var batch = [queue[index]]
            if batch[0].kind == .image || batch[0].kind == .screenshot {
                while index + batch.count < queue.count, batch.count < 8,
                      queue[index + batch.count].kind == batch[0].kind {
                    batch.append(queue[index + batch.count])
                }
            }
            batches.append(batch)
            index += batch.count
        }
        return batches
    }

    /// Compares the index with the current model and settings (`embedderSource`), without starting the model; a
    /// change empties the index (see `resetOnModelChange`) or throws `fingerprintMismatch`. Without a known source the
    /// check waits for the first file to embed.
    public func checkModel() throws {
        guard let embedderSource else { return }
        try adopt("\(embedderSource) | \(options.fingerprint)")
    }

    private func adopt(_ fingerprint: String) throws {
        guard let indexed = try store.meta("fingerprint"), indexed != fingerprint else { return }
        guard let resetOnModelChange else { throw IndexerError.fingerprintMismatch(index: indexed, now: fingerprint) }
        // Everything is queued again: a run that's under way goes on with its batch, and later runs take the rest.
        try store.resetAll()
        resetOnModelChange(indexed, fingerprint)
    }

    private func fullWorker() throws -> any Embedder {
        if let worker { return worker }
        let started = try makeEmbedder()
        let fingerprint = "\(started.info.vectorSource) | \(options.fingerprint)"
        do {
            try adopt(fingerprint)
        } catch {
            started.close()
            throw error
        }
        try store.setMeta("fingerprint", fingerprint)
        try store.setMeta("vector_source", started.info.vectorSource)
        worker = started
        return started
    }

    // MARK: Prepare (any thread: files only, no database, no model)

    /// A job read from disk and decoded, ready for the model. Its scratch files live in `folder`.
    struct Prepared: Sendable {
        let batch: [FileRecord]
        let step: Range<Int>?                // a long file's later step (`Job.step`)
        let folder: URL
        var outcomes: [Int: Outcome] = [:]   // files already settled (skipped or failed while reading)
        var payload = Payload.nothing
        var thumbnails: [Int: Data] = [:]
    }

    struct Outcome: Sendable {
        let state: String
        let detail: String?
    }

    enum Payload: Sendable {
        case nothing
        case images(screenshot: Bool, ready: [ReadyImage])
        /// `read`: the pages read (from 0) of the PDF's `total`.
        case pdf(pages: [PDFExtractor.Page], read: Range<Int>, total: Int, title: String?)
        /// `chunks`: the ones in `read` (from 0) of the document's `total` (counted up to `IndexOptions.maxChunks` + 1).
        case doc(chunks: [String], read: Range<Int>, total: Int, characters: Int)
        case audio(pieces: [MediaPiece], duration: Double)
        case video(frames: [MediaPiece], sound: [MediaPiece], duration: Double)
        case code(CodeExtractor.File)
    }

    struct ReadyImage: Sendable {
        let slot: Int
        let image: ImageExtractor.Prepared
        let ocr: String
    }

    /// A batch being prepared on the preparation queue.
    final class PendingBatch: @unchecked Sendable {
        private let ready = DispatchSemaphore(value: 0)
        private var value: Prepared?

        fileprivate func fulfill(_ prepared: Prepared) {
            value = prepared
            ready.signal()
        }

        /// Blocks until it's ready. Call once.
        func wait() -> Prepared {
            ready.wait()
            return value!
        }
    }

    private let preparing = DispatchQueue(label: "DigUp.prepare", qos: .utility)
    private var jobsPrepared = 0   // names the scratch folders

    /// The file being read (extracted) right now, and since when: for a watchdog. Apple's frameworks have run away on
    /// some files (PDF text extraction growing by gigabytes a minute, never returning), and nothing stops them from
    /// outside but ending the process, so it has to know which file that was. One value for the whole process, since
    /// files are read one at a time.
    public static var nowReading: (path: String, since: Date)? { readingLock.withLock { reading } }
    nonisolated(unsafe) private static var reading: (path: String, since: Date)?
    private static let readingLock = NSLock()

    private static func startReading(_ path: String) {
        readingLock.withLock { reading = (path, Date()) }
    }

    private func prepare(_ job: Job, following: [FileRecord]) -> PendingBatch {
        let pending = PendingBatch()
        jobsPrepared += 1
        let (options, folder) = (options, scratch.appendingPathComponent("batch-\(jobsPrepared)"))
        let cloud: CloudReader? = options.fetchCloud ? cloud : nil   // the code index never reads the cloud
        let directory = store.directory
        preparing.async {
            pending.fulfill(Self.prepare(job, options: options, into: folder, cloud: cloud,
                                         following: following, directory: directory))
        }
        return pending
    }

    /// Downloads `file` when it's only in the cloud. nil: it's here, and `ours` says this reader downloaded it (so
    /// it's this reader's to evict again after reading).
    private static func materialize(_ file: FileRecord, cloud: CloudReader?) -> (failure: Outcome?, ours: Bool) {
        guard let cloud else { return (nil, false) }
        switch cloud.materialize(file.path, size: file.size) {
        case .failed(let detail): return (Outcome(state: "failed", detail: detail), false)
        case .local(let ours): return (nil, ours)
        }
    }

    static func prepare(_ job: Job, options: IndexOptions, into folder: URL, cloud: CloudReader? = nil,
                        following: [FileRecord] = [], directory: URL? = nil) -> Prepared {
        let batch = job.files
        let images = job.isImageBatch
        if !images { cloud?.drainImages() }
        cloud?.releaseHeld(unless: job.step == nil ? nil : batch[0].path)
        defer { if !images { cloud?.retryEvictions() } }
        var prepared = Prepared(batch: batch, step: job.step, folder: folder)
        #if os(macOS)
        let cache = cloud != nil && job.step == nil && directory.map { CloudThumbnails.enabled(in: $0) } == true
        #endif
        let url = URL(fileURLWithPath: batch[0].path)
        startReading(batch[0].path)   // a download that doesn't come counts too
        defer { readingLock.withLock { reading = nil } }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            switch batch[0].kind {
            case .image, .screenshot:
                let screenshot = batch[0].kind == .screenshot
                var ready: [ReadyImage] = []
                func decode(_ slot: Int, _ result: CloudReader.Ready) throws {
                    let file = batch[slot]
                    let url = URL(fileURLWithPath: file.path)
                    if case .failed(let detail) = result {
                        prepared.outcomes[slot] = Outcome(state: "failed", detail: detail)
                        return
                    }
                    startReading(file.path)
                    do {
                        let image = try ImageExtractor.prepare(url, maxPixel: screenshot ? 1536 : 1024,
                                                               minSide: options.minImageSide, to: folder,
                                                               png: screenshot)
                        #if os(macOS)
                        if cache, case .local(ours: true) = result {
                            prepared.thumbnails[slot] = try? CloudThumbnails.jpeg(URL(fileURLWithPath: image.path),
                                                                                kind: .image, folder: folder)
                        }
                        #endif
                        let ocr = screenshot ? OCR.text(ofImageAt: url) : ""
                        ready.append(ReadyImage(slot: slot, image: image, ocr: ocr))
                    } catch let error as ExtractError {
                        if case .tooSmall = error {
                            prepared.outcomes[slot] = Outcome(state: "skipped", detail: "\(error)")
                        } else {
                            prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
                        }
                    }
                }
                if let cloud {
                    try cloud.readImages(batch, following: following, consume: decode)
                } else {
                    for slot in batch.indices { try decode(slot, .local(ours: false)) }
                }
                prepared.payload = .images(screenshot: screenshot, ready: ready)
            case .pdf:
                let cloudRead = materialize(batch[0], cloud: cloud)
                if let failure = cloudRead.failure {
                    prepared.outcomes[0] = failure
                    prepared.payload = .nothing
                    return prepared
                }
                defer {
                    if cloudRead.ours { cloud?.finishRead(batch[0].path, keepForSteps: job.step != nil) }
                }
                startReading(batch[0].path)
                // Long PDFs (books) get their first pages now and the rest after everything else.
                var wanted = 0..<0
                let read = try PDFExtractor.pages(of: url, range: { total in
                    wanted = (job.step ?? (total > options.bigPDFPages ? 0..<options.pdfStep : 0..<options.maxPages))
                        .clamped(to: 0..<min(total, options.maxPages))
                    return wanted
                }, minText: options.minPageText, renderPixels: 1400, to: folder)
                #if os(macOS)
                if cache && cloudRead.ours {
                    prepared.thumbnails[0] = try? CloudThumbnails.jpeg(url, kind: .pdf, folder: folder)
                }
                #endif
                prepared.payload = .pdf(pages: read.pages, read: wanted, total: read.total, title: read.title)
            case .doc:
                let cloudRead = materialize(batch[0], cloud: cloud)
                if let failure = cloudRead.failure {
                    prepared.outcomes[0] = failure
                    prepared.payload = .nothing
                    return prepared
                }
                defer {
                    if cloudRead.ours { cloud?.finishRead(batch[0].path, keepForSteps: job.step != nil) }
                }
                startReading(batch[0].path)
                // The chunks are cut the same way every time, so a later step goes on where the last one stopped.
                let text = try DocExtractor.text(of: url)
                let chunks = DocExtractor.chunks(text, limit: options.maxChunks + 1)
                let read = (job.step ?? 0..<options.docStep).clamped(to: 0..<min(chunks.count, options.maxChunks))
                prepared.payload = .doc(chunks: Array(chunks[read]), read: read, total: chunks.count,
                                        characters: text.count)
            case .audio:
                let cloudRead = materialize(batch[0], cloud: cloud)
                if let failure = cloudRead.failure {
                    prepared.outcomes[0] = failure
                    prepared.payload = .nothing
                    return prepared
                }
                defer { if cloudRead.ours { cloud?.evict(batch[0].path) } }
                startReading(batch[0].path)
                let (window, hop) = (options.audioWindow, options.audioHop)
                let (pieces, duration) = try runBlocking {
                    try await AudioExtractor.windows(of: url, window: window, hop: hop, to: folder)
                }
                prepared.payload = .audio(pieces: pieces, duration: duration)
            case .video:
                let cloudRead = materialize(batch[0], cloud: cloud)
                if let failure = cloudRead.failure {
                    prepared.outcomes[0] = failure
                    prepared.payload = .nothing
                    return prepared
                }
                defer { if cloudRead.ours { cloud?.evict(batch[0].path) } }
                startReading(batch[0].path)
                let (interval, window, hop) = (options.frameInterval, options.audioWindow, options.audioHop)
                let (frames, duration, hasAudio) = try runBlocking {
                    try await VideoExtractor.keyframes(of: url, every: interval, maxPixel: 1024, to: folder)
                }
                let sound = hasAudio
                    ? try runBlocking { try await AudioExtractor.windows(of: url, window: window, hop: hop, to: folder) }
                        .pieces
                    : []
                #if os(macOS)
                if cache && cloudRead.ours, let frame = frames.first {
                    prepared.thumbnails[0] = try? CloudThumbnails.jpeg(URL(fileURLWithPath: frame.path),
                                                                     kind: .image, folder: folder)
                }
                #endif
                prepared.payload = .video(frames: frames, sound: sound, duration: duration)
            case .code:
                prepared.payload = .code(try CodeExtractor.read(url, options: options))
            }
        } catch let error as ExtractError {
            if case .leftOut = error {
                prepared.outcomes[0] = Outcome(state: "skipped", detail: "\(error)")
            } else {
                for slot in batch.indices where prepared.outcomes[slot] == nil {
                    prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
                }
            }
            prepared.payload = .nothing
        } catch {
            for slot in batch.indices where prepared.outcomes[slot] == nil {
                prepared.outcomes[slot] = Outcome(state: "failed", detail: "\(error)")
            }
            prepared.payload = .nothing
        }
        return prepared
    }

    // MARK: Commit (the indexing thread: the model and the database)

    private func commit(_ prepared: Prepared) throws -> [(String, String?)] {
        let batch = prepared.batch
        let later = prepared.step != nil
        if let step = prepared.step, let outcome = prepared.outcomes[0] {
            return [try stopReading(batch[0], at: step.lowerBound, because: outcome.detail ?? outcome.state)]
        }
        var results = [(String, String?)](repeating: ("failed", nil), count: batch.count)
        for (slot, outcome) in prepared.outcomes {
            try store.finish(batch[slot].id, state: outcome.state, detail: outcome.detail)
            results[slot] = (outcome.state, outcome.detail)
        }
        do {
            switch prepared.payload {
            case .nothing:
                break
            case .images(let screenshot, let ready):
                try images(batch, screenshot: screenshot, ready: ready, results: &results)
            case .pdf(let pages, let read, let total, let title):
                results[0] = try pdf(batch[0], pages: pages, read: read, total: total, title: title, later: later)
            case .doc(let chunks, let read, let total, let characters):
                results[0] = try doc(batch[0], chunks: chunks, read: read, total: total, characters: characters,
                                     later: later)
            case .audio(let pieces, let duration):
                results[0] = try audio(batch[0], pieces: pieces, duration: duration)
            case .video(let frames, let sound, let duration):
                results[0] = try video(batch[0], frames: frames, sound: sound, duration: duration)
            case .code(let code):
                results[0] = try self.code(batch[0], code)
            }
        } catch let error as WorkerError {
            throw error
        } catch let error as IndexerError {
            throw error
        } catch {
            if let step = prepared.step { return [try stopReading(batch[0], at: step.lowerBound, because: "\(error)")] }
            for (slot, file) in batch.enumerated() where prepared.outcomes[slot] == nil {
                try store.finish(file.id, state: "failed", detail: "\(error)")
                results[slot] = ("failed", "\(error)")
            }
        }
        return results
    }

    /// A long file that can't be read any further: it keeps the pages or chunks read so far, which stay searchable,
    /// and counts as done rather than failed or waiting to be tried again and again.
    private func stopReading(_ file: FileRecord, at place: Int, because problem: String) throws -> (String, String?) {
        var info = try store.info(of: file.id)
        info["read_to"] = nil
        info["read_end"] = nil
        let unit = file.kind == .pdf ? "page" : "chunk"
        try store.finish(file.id, state: "done", detail: "read to \(unit) \(place), not after: \(problem)", info: info)
        return ("done", "stopped before \(unit) \(place + 1): \(problem)")
    }

    private func images(_ batch: [FileRecord], screenshot: Bool, ready: [ReadyImage],
                        results: inout [(String, String?)]) throws {
        guard !ready.isEmpty else { return }
        let worker = try fullWorker()
        let vectors = try worker.embedImages(ready.map(\.image.path),
                                             budget: screenshot ? options.screenshotBudget : options.photoBudget)
        try store.db.transaction {
            for (position, item) in ready.enumerated() {
                let file = batch[item.slot]
                guard let vector = vectors[position].vector else {
                    try store.finish(file.id, state: "failed", detail: vectors[position].error)
                    results[item.slot] = ("failed", vectors[position].error)
                    continue
                }
                try store.addSegment(file: file.id, kind: .image, modality: .image, vector: vector)
                // The words on screen are for keyword search: codes, names and errors typed exactly. Meaning comes from
                // the picture alone; a vector of the words made screenshots outrank better matches (2026-10-08).
                if !item.ocr.isEmpty {
                    try store.addSegment(file: file.id, kind: .ocr, modality: .text, excerpt: excerpt(item.ocr),
                                         text: item.ocr)
                }
                var info = ["width": "\(item.image.width)", "height": "\(item.image.height)"]
                if let taken = item.image.taken { info["taken"] = taken }
                if screenshot { info["ocr_chars"] = "\(item.ocr.count)" }
                try store.finish(file.id, state: "done", info: info)
                results[item.slot] = ("done", screenshot ? "ocr \(item.ocr.count) chars" : nil)
            }
        }
    }

    /// Pages `read` of a PDF (all of a short one, a step of a long one). A long one stays `partial` with `read_to` and
    /// `read_end` (pages, from 0) in its info until its last step.
    private func pdf(_ file: FileRecord, pages: [PDFExtractor.Page], read: Range<Int>, total: Int, title: String?,
                     later: Bool) throws -> (String, String?) {
        let end = min(total, options.maxPages)
        let unread = read.upperBound < end
        guard !pages.isEmpty || later || unread else {
            try store.finish(file.id, state: "skipped", detail: "no pages")
            return ("skipped", "no pages")
        }
        let title = title ?? URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
        let textPages = pages.filter { $0.imagePath == nil }
        // A page that's mostly digits (a table, a data listing) gets keyword search only.
        let wordPages = textPages.filter { SearchText.hasProse($0.text) }
        let imagePages = pages.filter { $0.imagePath != nil }
        let garbledPages = pages.filter { $0.garbled != nil }   // rendered too: among `imagePages`
        var textVectors: [Int: [Float]] = [:]   // by page number
        var imageVectors: [Embedding] = []
        var garbledVectors: [[Float]] = []
        if !wordPages.isEmpty || !imagePages.isEmpty {
            let worker = try fullWorker()
            let vectors = try worker.embedTexts(wordPages.map {
                Prompts.document(title: title, text: String($0.text.prefix(4000)))
            })
            textVectors = Dictionary(uniqueKeysWithValues: zip(wordPages.map(\.number), vectors))
            imageVectors = try worker.embedImages(imagePages.compactMap(\.imagePath), budget: options.pageBudget)
            garbledVectors = try worker.embedTexts(garbledPages.map {
                Prompts.document(title: title, text: String($0.garbled!.prefix(4000)))
            })
        }
        try store.db.transaction {
            // Meaning only: the garbled words are never shown or matched against what you type.
            for (page, vector) in zip(garbledPages, garbledVectors) {
                try store.addSegment(file: file.id, kind: .page, modality: .text, loc: Double(page.number), vector: vector)
            }
            for page in textPages {
                try store.addSegment(file: file.id, kind: .page, modality: .text, loc: Double(page.number),
                                     excerpt: excerpt(page.text), text: page.text, vector: textVectors[page.number])
            }
            for (page, embedding) in zip(imagePages, imageVectors) {
                try store.addSegment(file: file.id, kind: .pageImage, modality: .image, loc: Double(page.number),
                                     excerpt: page.text.isEmpty ? nil : excerpt(page.text), text: page.text,
                                     vector: embedding.vector)
            }
            var info = later ? try store.info(of: file.id) : [:]
            info["pages"] = "\(total)"
            info["scanned_pages"] = "\((info["scanned_pages"].flatMap(Int.init) ?? 0) + imagePages.count)"
            info["read_to"] = unread ? "\(read.upperBound)" : nil
            info["read_end"] = unread ? "\(end)" : nil
            let detail = unread ? "read to page \(read.upperBound) of \(total)"
                : end < total ? "the first \(end) of \(total) pages" : nil
            try store.finish(file.id, state: unread ? "partial" : "done", detail: detail, info: info)
        }
        let ocr = pages.filter(\.ocr).count
        let span = later ? "pages \(read.lowerBound + 1)–\(read.upperBound) of \(total)" : "\(pages.count)/\(total) pages"
        return (unread ? "partial" : "done", "\(span), \(imagePages.count) as images" + (ocr > 0 ? ", \(ocr) read by OCR" : ""))
    }

    /// Chunks `read` of a document (all of a short one, a step of a long one), the way `pdf` reads pages.
    private func doc(_ file: FileRecord, chunks: [String], read: Range<Int>, total: Int, characters: Int, later: Bool)
        throws -> (String, String?) {
        guard total > 0 else {
            try store.finish(file.id, state: "skipped", detail: "no text")
            return ("skipped", "no text")
        }
        let title = URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
        // Text that's mostly digits (a data dump saved as .txt) gets keyword search only.
        let worded = chunks.indices.filter { SearchText.hasProse(chunks[$0]) }
        let vectors = worded.isEmpty ? [] : try fullWorker().embedTexts(worded.map {
            Prompts.document(title: title, text: chunks[$0])
        })
        let vector = Dictionary(uniqueKeysWithValues: zip(worded, vectors))
        let end = min(total, options.maxChunks)
        let unread = read.upperBound < end
        try store.db.transaction {
            for (offset, chunk) in chunks.enumerated() {
                try store.addSegment(file: file.id, kind: .chunk, modality: .text,
                                     loc: Double(read.lowerBound + offset + 1), excerpt: excerpt(chunk), text: chunk,
                                     vector: vector[offset])
            }
            var info = ["chunks": "\(end)", "chars": "\(characters)"]
            info["read_to"] = unread ? "\(read.upperBound)" : nil
            info["read_end"] = unread ? "\(end)" : nil
            let detail = unread ? "read to chunk \(read.upperBound) of \(end)" : end < total ? "the first \(end) chunks" : nil
            try store.finish(file.id, state: unread ? "partial" : "done", detail: detail, info: info)
        }
        let span = later ? "chunks \(read.lowerBound + 1)–\(read.upperBound) of \(end)"
            : unread ? "\(chunks.count) of \(end) chunks" : "\(chunks.count) chunks"
        return (unread ? "partial" : "done",
                span + (worded.count < chunks.count ? ", \(chunks.count - worded.count) for keywords only" : ""))
    }

    /// A code file's stretches of lines (a notebook's of cells), each embedded with the file's path in its repo as its
    /// title, and kept with its lines for keyword search and for opening at the place.
    private func code(_ file: FileRecord, _ code: CodeExtractor.File) throws -> (String, String?) {
        guard !code.pieces.isEmpty else {
            try store.finish(file.id, state: "skipped", detail: "no code")
            return ("skipped", "no code")
        }
        // Lines that are mostly numbers and symbols (a table of constants) get keyword search only.
        let worded = code.pieces.indices.filter { SearchText.hasWords(code.pieces[$0].text) }
        let vectors = worded.isEmpty ? [] : try fullWorker().embedTexts(worded.map {
            Prompts.document(title: code.title, text: code.pieces[$0].text)
        })
        let vector = Dictionary(uniqueKeysWithValues: zip(worded, vectors))
        try store.db.transaction {
            for (offset, piece) in code.pieces.enumerated() {
                try store.addSegment(file: file.id, kind: code.cells == nil ? .lines : .cells, modality: .text,
                                     loc: Double(piece.first), locEnd: Double(piece.last),
                                     excerpt: CodeExtractor.summary(piece.text), text: piece.text, vector: vector[offset])
            }
            var info = ["lines": "\(code.lines)"]
            info["cells"] = code.cells.map(String.init)
            info["repo"] = code.repo
            try store.finish(file.id, state: "done", info: info)
        }
        return ("done", "\(code.pieces.count) stretches, \(code.cells.map { "\($0) cells" } ?? "\(code.lines) lines")"
                + (worded.count < code.pieces.count ? ", \(code.pieces.count - worded.count) for keywords only" : ""))
    }

    private func audio(_ file: FileRecord, pieces: [MediaPiece], duration: Double) throws -> (String, String?) {
        guard !pieces.isEmpty else {
            try store.finish(file.id, state: "skipped", detail: "silent or shorter than 2 s")
            return ("skipped", "silent or too short")
        }
        let vectors = try fullWorker().embedAudio(pieces.map(\.path))
        try store.db.transaction {
            for (piece, embedding) in zip(pieces, vectors) {
                try store.addSegment(file: file.id, kind: .audio, modality: .audio, loc: piece.start, locEnd: piece.end,
                                     vector: embedding.vector)
            }
            try store.finish(file.id, state: "done", info: ["duration": String(format: "%.1f", duration)])
        }
        return ("done", "\(pieces.count) windows, \(Int(duration)) s")
    }

    private func video(_ file: FileRecord, frames: [MediaPiece], sound: [MediaPiece], duration: Double) throws
        -> (String, String?) {
        guard !frames.isEmpty || !sound.isEmpty else {
            try store.finish(file.id, state: "skipped", detail: "no frames or sound")
            return ("skipped", "no frames or sound")
        }
        let worker = try fullWorker()
        let frameVectors = try worker.embedImages(frames.map(\.path), budget: options.frameBudget)
        let soundVectors = try worker.embedAudio(sound.map(\.path))
        try store.db.transaction {
            for (frame, embedding) in zip(frames, frameVectors) {
                try store.addSegment(file: file.id, kind: .frame, modality: .image, loc: frame.start,
                                     locEnd: frame.end, vector: embedding.vector)
            }
            for (piece, embedding) in zip(sound, soundVectors) {
                try store.addSegment(file: file.id, kind: .audio, modality: .audio, loc: piece.start,
                                     locEnd: piece.end, vector: embedding.vector)
            }
            try store.finish(file.id, state: "done", info: ["duration": String(format: "%.1f", duration),
                                                            "frames": "\(frames.count)", "sound_windows": "\(sound.count)"])
        }
        return ("done", "\(frames.count) frames, \(sound.count) sound windows, \(Int(duration)) s")
    }
}
