import DigUpKit
import Foundation

/// What the menubar shows about the index.
nonisolated struct EngineStatus: Sendable, Equatable {
    enum Activity: Sendable, Equatable {
        case starting
        case idle
        case syncing
        case indexing(done: Int, total: Int)
        /// The rest of long PDFs and documents (`Indexer.finishLongFiles`): `done` of the `total` pages and chunks this
        /// pass set out to read, `files` long files still unfinished.
        case finishing(done: Int, total: Int, files: Int)
        case failed(String)
    }

    /// The query encoder: a text-only worker process started when the panel opens.
    enum Encoder: Sendable, Equatable {
        case stopped
        case starting
        case ready
        case unavailable
    }

    var activity = Activity.starting
    var encoder = Encoder.stopped
    var files = 0        // in the index, any state
    var searchable = 0   // done or partial
    var pending = 0      // waiting to be embedded
    var unfinished = 0   // long files with pages or chunks still to read (the backfill's rules hold them up too)
    var vectors = 0
    var paused = false
    var waitingFor: String?   // why the backfill waits ("on battery"), if it does
    /// Outside the set hours ("Index only at set hours"): when indexing may run again (`IndexSchedule`).
    var heldUntil: Date?
    /// The helper found no model yet (it's downloading): files are found and named, nothing gets embedded.
    var waitingForModel = false
    /// Chosen folders that aren't there right now (an unplugged drive): skipped, and their files kept.
    var missingRoots: [String] = []
    /// Chosen folders macOS doesn't let Truffly read (Privacy & Security → Files and Folders): skipped, files kept.
    var unreadableRoots: [String] = []
    /// What the last sync left out under each chosen folder, by reason (files inside code projects, other types, cloud
    /// placeholders…), for the Folders tab.
    var leftOut: [String: [String: Int]] = [:]
    /// Files only in the cloud under each chosen folder, whether or not `fetchCloud` reads them: the Folders tab says
    /// how many there are either way.
    var cloudOnly: [String: Int] = [:]
    /// The code index, when code search is on.
    var code = Code()

    struct Code: Sendable, Equatable {
        var files = 0
        var searchable = 0
        var pending = 0
        var vectors = 0
        /// Files being read into the code index (`done` of `total`), or nil.
        var indexing: Progress?
        /// Code folders that aren't there right now (an unplugged drive): skipped, and their files kept.
        var missingRoots: [String] = []
        /// Code folders macOS doesn't let Truffly read: skipped, files kept.
        var unreadableRoots: [String] = []
    }

    struct Progress: Sendable, Equatable {
        var done: Int
        var total: Int
    }
}

/// The engine host: search, the query encoder, and the indexing helper, all off the main thread.
///
/// Indexing runs in a helper process (`Contents/Helpers/truffly index-service`) that exits when it's done:
/// extraction is heavy (Vision OCR alone keeps ~100 MB of models in the process that ran it), and the app has to stay
/// small while idle. The app watches the folders and tells the helper when to sync, pause, or run the backfill.
///
/// Every engine object is confined to one serial queue:
/// - `indexQueue` (utility QoS) talks to the indexing helper.
/// - `searchQueue` (user-initiated) owns the `Searcher` and its read connection. SQLite's WAL mode lets it read while
///   the helper writes, so a search never waits for indexing.
/// - `encoderQueue` (user-initiated) owns the query encoder, a worker process whose cold start (~0.35 s) must never
///   hold up keyword results.
/// The main thread never waits on any of them: work goes in with `async`, results come back through async
/// functions and `onStatus`.
///
/// The folders can change while it runs (`setFolders`): the watcher follows, and the helper restarts with them.
nonisolated final class Engine: @unchecked Sendable {
    /// A query's vector and the model that made it (vectors from different models can't be compared).
    struct QueryVector: Sendable {
        let values: [Float]
        let source: String
    }

    let indexDirectory: URL
    let modelsDirectory: URL
    private let hasCustomEncoderIdle: Bool
    private let hasCustomVectorIdle: Bool
    private let indexQueue = DispatchQueue(label: "Truffly.index", qos: .utility)
    private let searchQueue = DispatchQueue(label: "Truffly.search", qos: .userInitiated)
    private let preloadQueue = DispatchQueue(label: "Truffly.preload", qos: .utility)
    private let encoderQueue = DispatchQueue(label: "Truffly.encoder", qos: .userInitiated)

    private let watchQueue = DispatchQueue(label: "Truffly.watch", qos: .utility)

    // indexQueue only
    private var helper: Process?
    private var helperInput: FileHandle?
    private var helperStarted = Date()
    private var helperOutput = Data()
    /// The folders changed while a helper ran: start a new one with them when it's gone.
    private var restartHelper = false
    /// A start asked while a helper was still on its way out (Resume right after Pause, the hours beginning): the
    /// next one starts once it's gone, whatever its exit status.
    private var startWanted = false
    /// When the helper's watchdog ended it lately (`stoppedOnFile`).
    private var watchdogStops: [Date] = []
    /// The helper's exit status when its watchdog ended it on a file (`digup`'s Watchdog: EX_TEMPFAIL).
    private static let stoppedOnFile: Int32 = 75
    /// The next helper drops files under folders that are no longer chosen. At launch too, in case the folders
    /// changed while a helper had no time to; but an app with no folders at all never empties the index by itself.
    private var pruneWanted: Bool
    /// When a sync was last asked for that no helper has started yet; a helper that exits before doing it is
    /// restarted.
    private var syncWantedAt: Date?
    private var nextSearcherRefresh = Date.distantPast
    private var nextCodeRefresh = Date.distantPast
    private var memoryPressure: DispatchSourceMemoryPressure?

    /// Code search: the code index once code has been quiet this long (a file being edited changes on every save, a
    /// branch switch or a build changes many at once), or at least this often while it keeps changing.
    let codeQuietSeconds: Double
    let codeLongestWait: Double = 600

    // watchQueue only
    private var watcher: FolderWatcher?
    /// The chosen folders and the skipped ones as the watcher reports paths (real paths too: /private/var for /var).
    private var watchedRoots: [String] = []
    private var watchedSkips: [String] = []
    private var syncDebounce: DispatchWorkItem?
    private var cloudChanges = CloudChanges()
    private var codeWatcher: FolderWatcher?
    private var codeSyncDebounce: DispatchWorkItem?
    private var codeChangedSince: Date?

    // Any thread, under `lock`
    private var paused = false
    private var heldUntil: Date?
    private var performanceMode: PerformanceMode
    private var encoderIdleSeconds: Double
    private var vectorIdleSeconds: Double
    private var minLargeReloadInterval: Double
    private var maxScoreWorkers: Int
    private var resourceSignals: ResourceSignals
    private var activeDecision: ResourceDecision
    private var searchPanelOpen = false
    private var searchPulseActive = false
    private var searchPulseExit: DispatchWorkItem?
    private var roots: [URL]
    private var excluded: [URL]
    private var excludedTypes: [String]
    private var codeRoots: [URL]
    private var codeExcluded: [URL]
    private var fetchCloud: Bool

    func notePreviewTransfer(_ path: String, state: String) {
        watchQueue.async { [self] in cloudChanges.record(path, state: state) }
    }

    // indexQueue only
    /// Code search was turned off: the code index goes once no helper has it open.
    private var deleteCodeIndex = false

    // searchQueue only
    private var searcher: Searcher?
    private var searchStore: IndexStore?
    private var codeSearcher: Searcher?
    private var codeStore: IndexStore?
    private var warnedAboutSource = false
    private var vectorIdleExit: DispatchWorkItem?

    // encoderQueue only
    private var encoder: EmbeddingWorker?
    private var encoderFailed = false
    private var encoderIdleExit: DispatchWorkItem?
    private var vectorCache = QueryVectorCache(limit: 256)

    // Any thread, under `lock`: the newest text typed, so embed-ahead requests that went stale are skipped.
    private var newestTyped: String?
    private var loadGeneration: UInt64 = 0
    private var preloadInFlight = false
    private var newestKeywordID: UInt64 = 0
    private var newestMeaningID: UInt64 = 0

    // Any thread, under `lock`
    private let lock = NSLock()
    private var status = EngineStatus()
    private var statusPostPending = false
    private let onStatus: @MainActor @Sendable (EngineStatus) -> Void

    /// `resourceSignals`: initial power/thermal/Low Power Mode state from `PowerPolicy`.
    init(settings: AppSettings, resourceSignals: ResourceSignals, heldUntil: Date?,
         onStatus: @escaping @MainActor @Sendable (EngineStatus) -> Void) {
        indexDirectory = settings.indexDirectory
        modelsDirectory = settings.modelsDirectory
        let defaults = AppSettings.defaults
        hasCustomEncoderIdle = defaults.object(forKey: "encoderIdleSeconds") != nil
        hasCustomVectorIdle = defaults.object(forKey: "vectorIdleSeconds") != nil
        performanceMode = settings.performanceMode
        encoderIdleSeconds = settings.encoderIdleSeconds
        vectorIdleSeconds = settings.vectorIdleSeconds
        minLargeReloadInterval = settings.performanceMode.profile.minReloadIntervalSeconds
        maxScoreWorkers = settings.performanceMode.profile.maxScoreWorkers
        roots = settings.roots
        excluded = settings.excludedFolders
        excludedTypes = settings.excludedTypes
        fetchCloud = settings.fetchCloud
        codeRoots = settings.codeRoots
        codeExcluded = settings.codeExcluded
        codeQuietSeconds = settings.codeQuietSeconds
        pruneWanted = !settings.roots.isEmpty
        self.resourceSignals = resourceSignals
        activeDecision = ResourcePolicy.evaluate(resourceSignals, mode: settings.performanceMode)
        self.heldUntil = heldUntil
        self.onStatus = onStatus
        status.waitingFor = activeDecision.backfillBlocker
        status.heldUntil = heldUntil
        installMemoryPressureHandler()
    }

    deinit {
        memoryPressure?.cancel()
        searchPulseExit?.cancel()
    }

    /// Responds to macOS memory pressure events (`.normal`, `.warning`, `.critical`):
    /// - `.warning` clears disposable caches, releases loaded vectors, pauses backfill, and throttles helper work.
    /// - `.critical` also stops the warm query encoder and asks the indexing helper to exit immediately.
    /// - `.normal` clears the memory pressure signal so paused backfill can resume.
    private func installMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: searchQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = self.memoryPressure?.data ?? []
            let level: MemoryLevel = flags.contains(.critical) ? .critical : (flags.contains(.warning) ? .warning : .normal)
            if level == .normal {
                self.setMemoryPressure(.normal)
                return
            }
            let critical = level == .critical
            let released = self.releaseVectorsIfLoaded()
            DispatchQueue.main.async {
                Thumbnails.shared.clear()
                Previews.shared.clear()
            }
            self.encoderQueue.async { [self] in
                if critical {
                    self.stopEncoder()
                } else {
                    self.vectorCache.removeAll()
                }
            }
            self.setMemoryPressure(level)
            if released || critical {
                log("memory pressure (\(critical ? "critical" : "warning")): released caches"
                    + (released ? " and vectors" : "") + (critical ? ", encoder and helper" : ""))
            }
        }
        source.resume()
        memoryPressure = source
    }

    // searchQueue only
    @discardableResult
    private func releaseVectorsIfLoaded() -> Bool {
        lock.withLock { loadGeneration &+= 1 }
        vectorIdleExit?.cancel()
        vectorIdleExit = nil
        let hadMain = searcher?.vectorsLoaded == true
        let hadCode = codeSearcher?.vectorsLoaded == true
        guard hadMain || hadCode else { return false }
        searcher?.releaseVectors()
        codeSearcher?.releaseVectors()
        returnFreedMemory()
        return true
    }

    // searchQueue only
    private func scheduleVectorRelease() {
        vectorIdleExit?.cancel()
        let timeout = lock.withLock { vectorIdleSeconds }
        let exit = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.releaseVectorsIfLoaded() {
                log("vectors: idle for \(Int(timeout)) s, released")
            }
        }
        vectorIdleExit = exit
        searchQueue.asyncAfter(deadline: .now() + timeout, execute: exit)
    }

    // MARK: Status

    /// Changes the status and tells the main thread, at most ~10 times a second however often it changes.
    private func update(_ change: (inout EngineStatus) -> Void) {
        let post = lock.withLock {
            change(&status)
            defer { statusPostPending = true }
            return !statusPostPending
        }
        guard post else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            let latest = lock.withLock {
                statusPostPending = false
                return status
            }
            MainActor.assumeIsolated { onStatus(latest) }
        }
    }

    // MARK: Start

    /// Opens the searcher first (creating the index if it's new), so a search asked for right after launch already
    /// finds it on its queue; then starts the indexing helper, which syncs with the folders.
    func start() {
        searchQueue.async { [self] in
            guard openSearcher() else {
                update { $0.activity = .failed("Can't open the index") }
                return
            }
            indexQueue.async { [self] in startHelper() }
        }
        watchQueue.async { [self] in
            startWatching()
            startWatchingCode()
        }
    }

    var folders: (roots: [URL], excluded: [URL]) {
        lock.withLock { (roots, excluded) }
    }

    var hasCode: Bool { lock.withLock { !codeRoots.isEmpty } }

    /// New code folders (none: code search off). The helper restarts with them; without any, the code index is deleted
    /// once the helper is gone.
    func setCodeFolders(roots: [URL], excluded: [URL]) {
        let wasOn = lock.withLock { () -> Bool in
            defer {
                codeRoots = roots
                codeExcluded = excluded
            }
            return !codeRoots.isEmpty
        }
        log("code folders: \(roots.map { tildePath($0.path) })"
            + (excluded.isEmpty ? "" : " minus \(excluded.map { tildePath($0.path) })"))
        if roots.isEmpty { update { $0.code = EngineStatus.Code() } }
        watchQueue.async { [self] in startWatchingCode() }
        searchQueue.async { [self] in
            // The code index's own connection closes before the file can go.
            if roots.isEmpty {
                codeSearcher = nil
                codeStore = nil
            } else if codeSearcher == nil {
                openCodeSearcher()
            }
            indexQueue.async { [self] in
                pruneWanted = true
                // Off: the index goes once no helper has it open. On again before that: it stays (and is pruned).
                deleteCodeIndex = roots.isEmpty && (wasOn || deleteCodeIndex)
                if helper != nil {
                    restartHelper = true
                    stopHelper()
                } else {
                    removeCodeIndexIfAsked()
                    startHelper()
                }
            }
        }
    }

    /// New folders or exclusions: the watcher follows, and the helper restarts with them once its current batch is
    /// done. Files under folders that are no longer chosen, or newly excluded, leave the index.
    func setFolders(roots: [URL], excluded: [URL], excludedTypes: [String]) {
        lock.withLock {
            self.roots = roots
            self.excluded = excluded
            self.excludedTypes = excludedTypes
        }
        log("folders: \(roots.map { tildePath($0.path) })" + (excluded.isEmpty ? "" : " minus \(excluded.map { tildePath($0.path) })")
            + (excludedTypes.isEmpty ? "" : " · skipping .\(excludedTypes.joined(separator: ", ."))"))
        update {
            $0.missingRoots = []
            $0.unreadableRoots = []
            if roots.isEmpty { $0.activity = .idle }
        }
        watchQueue.async { [self] in startWatching() }
        indexQueue.async { [self] in
            pruneWanted = true
            if helper != nil {
                restartHelper = true
                stopHelper()
            } else {
                startHelper()
            }
        }
    }

    /// Read files only in the cloud (`fetchCloud`). The helper restarts with the setting: a sync then takes the
    /// placeholders in, or lets go of them when it's turned off again.
    func setFetchCloud(_ on: Bool) {
        lock.withLock { fetchCloud = on }
        log("cloud: \(on ? "reading files only in the cloud" : "skipping files only in the cloud")")
        indexQueue.async { [self] in
            if helper != nil {
                restartHelper = true
                stopHelper()
            } else {
                startHelper()
            }
        }
    }

    /// The model has finished downloading: index what's waiting, and meaning search may start.
    func modelArrived() {
        update { $0.waitingForModel = false }
        encoderQueue.async { [self] in encoderFailed = false }
        indexQueue.async { [self] in requestSync() }
    }

    /// A drive was connected or ejected: a missing folder may be back (or gone).
    func volumesChanged() {
        watchQueue.async { [self] in
            startWatching()
            startWatchingCode()
        }
        indexQueue.async { [self] in
            requestSync()
            if hasCode { send("sync code") }
        }
    }

    /// Replaces this app's index with a safe online-backup copy of an existing DigUp index.
    /// Stops the helper and closes local SQLite connections first, then reopens and resumes indexing.
    func replaceIndex(from source: DigUpImport.Source) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            indexQueue.async { [self] in
                let running = helper
                restartHelper = false
                if let running {
                    stopHelper(within: 10)
                    // Wait off the serial indexQueue so helperExited can run there.
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        let deadline = Date().addingTimeInterval(12)
                        while running.isRunning, Date() < deadline {
                            Thread.sleep(forTimeInterval: 0.1)
                        }
                        if running.isRunning { running.terminate() }
                        swapIndex(from: source, continuation: continuation)
                    }
                } else {
                    swapIndex(from: source, continuation: continuation)
                }
            }
        }
    }

    private func swapIndex(from source: DigUpImport.Source, continuation: CheckedContinuation<Void, Error>) {
        searchQueue.async { [self] in
            searcher = nil
            searchStore = nil
            codeSearcher = nil
            codeStore = nil
            do {
                try DigUpImport.copyIndex(from: source, to: indexDirectory)
                guard openSearcher() else {
                    throw DigUpImport.ImportError.sqliteError("could not reopen the imported index")
                }
                indexQueue.async { [self] in
                    if !folders.roots.isEmpty { startHelper() }
                }
                continuation.resume()
            } catch {
                _ = openSearcher()
                indexQueue.async { [self] in
                    if !folders.roots.isEmpty { startHelper() }
                }
                continuation.resume(throwing: error)
            }
        }
    }

    private func openSearcher() -> Bool {
        let started = Date()
        do {
            // Keyword search only until the panel opens: the vectors load then, and leave with the query encoder.
            let store = try IndexStore(directory: indexDirectory)
            let workers = lock.withLock { maxScoreWorkers }
            let searcher = try Searcher(store: store, loadVectors: false, maxScoreWorkers: workers)
            self.searcher = searcher
            searchStore = store
            if let counts = try? store.counts() { apply(counts) }
            log("engine: searcher ready in \(ms(since: started))")
            if hasCode { openCodeSearcher() }
            returnFreedMemory()
            return true
        } catch {
            log("can't open the index at \(indexDirectory.path): \(error)")
            return false
        }
    }

    /// The code index's searcher (searchQueue), when code search is on; its vectors load with the first search of code.
    private func openCodeSearcher() {
        do {
            let store = try IndexStore(directory: indexDirectory, file: IndexStore.codeFile)
            let workers = lock.withLock { maxScoreWorkers }
            codeSearcher = try Searcher(store: store, loadVectors: false, maxScoreWorkers: workers)
            codeStore = store
            if let counts = try? store.counts() { applyCode(counts) }
        } catch {
            log("can't open the code index: \(error)")
        }
    }

    /// Code search was turned off: its index goes (indexQueue, with no helper running).
    private func removeCodeIndexIfAsked() {
        guard deleteCodeIndex, helper == nil else { return }
        deleteCodeIndex = false
        let file = indexDirectory.appendingPathComponent(IndexStore.codeFile)
        for path in [file.path, file.path + "-wal", file.path + "-shm"] where FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.removeItem(atPath: path)
        }
        log("code search off: the code index was deleted")
    }

    private func applyCode(_ counts: IndexStore.Counts) {
        var files = 0, searchable = 0, pending = 0
        for states in counts.byKindAndState.values {
            for (state, count) in states {
                files += count
                if state == "done" || state == "partial" { searchable += count }
                if state == "pending" { pending += count }
            }
        }
        update {
            $0.code.files = files
            $0.code.searchable = searchable
            $0.code.pending = pending
            $0.code.vectors = counts.vectors
        }
    }

    private func apply(_ counts: IndexStore.Counts) {
        var files = 0, searchable = 0, pending = 0
        for states in counts.byKindAndState.values {
            for (state, count) in states {
                files += count
                if state == "done" || state == "partial" { searchable += count }
                if state == "pending" { pending += count }
            }
        }
        update {
            $0.files = files
            $0.searchable = searchable
            $0.pending = pending
            $0.vectors = counts.vectors
            $0.unfinished = counts.unfinished
        }
    }

    // MARK: Indexing (in the helper process)

    /// Watches the chosen folders that are there (a missing one is picked up when a drive connects).
    private func startWatching() {
        watcher = nil
        let (roots, excluded) = lock.withLock { (self.roots, self.excluded) }
        let present = roots.filter(AppSettings.isFolder)
        func spellings(_ folders: [URL]) -> [String] {
            Array(Set(folders.flatMap { [$0.path, FolderSelection.realPath($0.path)] }))
        }
        watchedRoots = spellings(present)
        watchedSkips = spellings(excluded)
        guard !present.isEmpty else { return }
        watcher = FolderWatcher(paths: present.map(\.path), latency: 0.25, queue: watchQueue) { [weak self] changes in
            self?.foldersChanged(changes)
        }
        log(watcher == nil ? "watch: can't watch the folders" : "watch: \(present.count) folders")
    }

    /// Watches the code folders that are there, as `startWatching` does the others.
    private func startWatchingCode() {
        codeWatcher = nil
        codeSyncDebounce?.cancel()
        codeChangedSince = nil
        let present = lock.withLock { codeRoots }.filter(AppSettings.isFolder)
        guard !present.isEmpty else { return }
        codeWatcher = FolderWatcher(paths: present.map(\.path), latency: 2, queue: watchQueue) { [weak self] changes in
            self?.codeChanged(changes.map(\.path))
        }
        log(codeWatcher == nil ? "watch: can't watch the code folders" : "watch: \(present.count) code folders")
    }

    /// FSEvents in the code folders, on watchQueue. Code that's being worked on changes all the time: the code index
    /// catches up once it's been quiet for `codeQuietSeconds` (or every `codeLongestWait` while it isn't). Changes
    /// code search never reads (git's own files, builds, dependencies) don't count.
    private func codeChanged(_ paths: [String]) {
        let relevant = paths.filter { path in
            !path.split(separator: "/").contains { part in
                part.hasPrefix(".") || Self.codeNoise.contains(String(part))
            }
        }
        guard !relevant.isEmpty else { return }
        let now = Date()
        if codeChangedSince == nil { codeChangedSince = now }
        codeSyncDebounce?.cancel()
        let work = DispatchWorkItem { [self] in
            codeChangedSince = nil
            log("watch: code changed (\((relevant.first as NSString?)?.lastPathComponent ?? ""))")
            indexQueue.async { [self] in requestCodeSync() }
        }
        codeSyncDebounce = work
        let waited = now.timeIntervalSince(codeChangedSince ?? now)
        watchQueue.asyncAfter(deadline: .now() + max(0, min(codeQuietSeconds, codeLongestWait - waited)), execute: work)
    }

    /// Folders whose changes don't concern the code index (what `Rules` keeps code search out of, by name).
    private static let codeNoise: Set<String> = [
        "node_modules", "bower_components", "venv", "site-packages", "__pycache__", "DerivedData", "Pods", "Carthage",
        "vendor", "Vendor", "third_party", "build", "Build", "dist", "out", "target", "obj", "coverage", "wandb",
        "mlruns", "lightning_logs",
    ]

    private func requestCodeSync() {
        if helper != nil { send("sync code") } else { startHelper() }
    }

    /// FSEvents, on watchQueue. Waits for things to settle (a copy in progress, a burst of screenshots), then asks
    /// the helper to sync; a running batch yields to that at its next boundary. Changes to files the crawl never
    /// indexes (databases, logs, temp files) don't count: each sync rereads every folder.
    private func foldersChanged(_ changes: [FolderWatcher.Change]) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let types = lock.withLock { Set(excludedTypes) }
        let paths = changes.filter { change in
            watchedRoots.contains { Rules.isWalked(change.path, root: $0, home: home, excluded: watchedSkips) }
                && Rules.changeMayMatter(change.path, isFolder: change.isFolder, excludedExtensions: types)
        }.map(\.path)
        guard cloudChanges.enqueue(paths) else { return }
        syncDebounce?.cancel()
        let work = DispatchWorkItem { [self] in
            // The helper's notification and FSEvents can arrive in either order.
            guard cloudChanges.needsSync() else { return }
            log("watch: changes require a sync")
            indexQueue.async { [self] in requestSync() }
        }
        syncDebounce = work
        watchQueue.asyncAfter(deadline: .now() + 0.75, execute: work)
    }

    private func requestSync() {
        syncWantedAt = Date()
        if helper != nil { send("sync") } else { startHelper() }
    }

    /// Starts `digup index-service` unless one is running (or indexing is paused). It syncs first, indexes up to
    /// 50 new files on any power source, then the backfill if the power policy allows; it exits a minute after
    /// its last file. Before the model has downloaded it only syncs (file names become searchable) and exits.
    private func startHelper() {
        let (roots, excluded, types, paused, backfill, throttleMs, fetchCloud): ([URL], [URL], [String], Bool, Bool, Int, Bool)
            = lock.withLock {
                (self.roots, self.excluded, self.excludedTypes,
                 self.paused || heldUntil != nil || activeDecision.stopHelper,
                 activeDecision.backfillBlocker == nil, activeDecision.throttleMs, self.fetchCloud)
            }
        let (codeRoots, codeExcluded) = lock.withLock { (self.codeRoots, self.codeExcluded) }
        guard helper == nil, !paused else {
            // Paused, or outside the set hours: the next start syncs. Launched outside them, it never started.
            if helper == nil { update { if case .starting = $0.activity { $0.activity = .idle } } }
            // One still stopping (Resume right after Pause): a new one once it's gone, whatever its exit says.
            else if !paused { startWanted = true }
            return
        }
        startWanted = false
        guard !roots.isEmpty || !codeRoots.isEmpty || pruneWanted else {
            update { $0.activity = .idle }
            return
        }
        let process = Process()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/truffly")
        var arguments = ["index-service", "--index", indexDirectory.path]
        if backfill { arguments.append("--backfill") }
        if throttleMs > 0 { arguments += ["--throttle-ms", String(throttleMs)] }
        if pruneWanted { arguments.append("--prune") }
        for folder in excluded { arguments += ["--exclude", folder.path] }
        for type in types { arguments += ["--exclude-ext", type] }
        if fetchCloud { arguments.append("--fetch-cloud") }
        for folder in codeRoots { arguments += ["--code-root", folder.path] }
        for folder in codeExcluded { arguments += ["--code-exclude", folder.path] }
        // Dev runs can give the helper more (-debugHelperArgs "--time-limit 0": its watchdog stops on every file).
        if UserDefaults.standard.string(forKey: "defaultsSuite") != nil,
           let extra = UserDefaults.standard.string(forKey: "debugHelperArgs") {
            arguments += extra.split(separator: " ").map(String.init)
        }
        process.arguments = arguments + roots.map(\.path)
        process.environment = ProcessInfo.processInfo.environment.merging(["TRUFFLY_MODELS": modelsDirectory.path]) { $1 }
        process.qualityOfService = .utility
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = Self.appendingHandle(indexDirectory.appendingPathComponent("indexer.log"))
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            guard let self else { return }
            indexQueue.async { self.received(data) }
        }
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            guard let self else { return }
            indexQueue.async { self.helperExited(status: status) }
        }
        do {
            try process.run()
        } catch {
            log("indexer: can't start \(process.executableURL?.path ?? "the helper"): \(error)")
            update { $0.activity = .failed("Can't start indexing") }
            return
        }
        helper = process
        helperInput = input.fileHandleForWriting
        helperStarted = Date()
        helperOutput = Data()
        pruneWanted = false
        update {   // the helper says first if any are still missing or unreadable
            $0.missingRoots = []
            $0.unreadableRoots = []
            $0.code.missingRoots = []
            $0.code.unreadableRoots = []
        }
        log("indexer: started (pid \(process.processIdentifier))")
    }

    /// Asks the helper to stop (it does between files) and ends it if it's still there some seconds later: a helper
    /// stuck in one file never gets to the next, and Pause or a change of folders has to work anyway. What it was
    /// reading is read again next time.
    private func stopHelper(within seconds: Double = 15) {
        send("stop")
        guard let process = helper else { return }
        indexQueue.asyncAfter(deadline: .now() + seconds) { [self] in
            guard helper === process, process.isRunning else { return }
            log("indexer: still running \(Int(seconds)) s after stop; ending it")
            process.terminate()
        }
    }

    private func send(_ command: String) {
        do {
            try helperInput?.write(contentsOf: Data((command + "\n").utf8))
        } catch {
            // It's on its way out; `helperExited` restarts it if a sync is still owed.
            log("indexer: couldn't send \"\(command)\": \(error)")
        }
    }

    private func received(_ data: Data) {
        helperOutput.append(data)
        while let newline = helperOutput.firstIndex(of: 0x0A) {
            let line = helperOutput[helperOutput.startIndex..<newline]
            helperOutput.removeSubrange(helperOutput.startIndex...newline)
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(event)
        }
    }

    private func handle(_ event: [String: Any]) {
        func int(_ key: String) -> Int { event[key] as? Int ?? 0 }
        if event["code"] as? Bool == true { return handleCode(event) }
        switch event["event"] as? String {
        case "scanning":
            update {
                if case .failed = $0.activity { return }
                $0.activity = .syncing
            }
        case "sync":
            if let started = event["started"] as? Double, let wanted = syncWantedAt,
               started >= wanted.timeIntervalSince1970 {
                syncWantedAt = nil
            }
            applyCounts(event)
            if let leftOut = event["left_out"] as? [String: [String: Int]] { update { $0.leftOut = leftOut } }
            if let cloudOnly = event["cloud_only"] as? [String: Int] { update { $0.cloudOnly = cloudOnly } }
            update { if case .syncing = $0.activity { $0.activity = .idle } }
            if int("new") > 0 { update { $0.activity = .indexing(done: 0, total: int("new")) } }
            log("sync: \(int("added")) new · \(int("changed")) changed · \(int("moved")) moved · "
                + "\(int("removed")) removed · \(int("unchanged")) unchanged"
                + (int("retried") > 0 ? " · \(int("retried")) cloud retried" : "")
                + " in \(int("ms")) ms")
        case "file":
            let (done, total) = (int("done"), int("total"))
            update { $0.activity = .indexing(done: done, total: total) }
            if event["new"] as? Bool == true, let path = event["path"] as? String {
                log(String(format: "index: %@ %@ in %.2f s", (path as NSString).lastPathComponent,
                           event["state"] as? String ?? "?", event["seconds"] as? Double ?? 0))
            }
            refreshSearcher(force: false)
        case "rest":
            update { $0.activity = .finishing(done: int("done"), total: int("total"), files: int("files")) }
            refreshSearcher(force: false)
        case "summary":
            let states = (event["states"] as? [String: Int] ?? [:]).sorted { $0.key < $1.key }
                .map { "\($0.value) \($0.key)" }.joined(separator: " · ")
            let what = event["rest"] as? Bool == true ? "the rest of long files"
                : event["new"] as? Bool == true ? "new files" : "backfill"
            log("index: \(what): \(states) in \(int("ms")) ms")
        case "idle":
            applyCounts(event)
            update { $0.activity = .idle }
            refreshSearcher(force: true)
        case "waiting":
            applyCounts(event)
            update {
                $0.activity = .idle
                $0.waitingForModel = true
            }
            log("indexer: waiting for the model to download")
        case "missing":
            let folders = event["folders"] as? [String] ?? []
            let unreadable = event["unreadable"] as? [String] ?? []
            update {
                $0.missingRoots = folders
                $0.unreadableRoots = unreadable
            }
            if !folders.isEmpty { log("indexer: not connected: \(folders.map(tildePath))") }
            if !unreadable.isEmpty { log("indexer: no access: \(unreadable.map(tildePath))") }
        case "stopped":
            log("indexer: skipped \(tildePath(event["path"] as? String ?? "?")): it \(event["why"] as? String ?? "")")
        case "rescan":
            log("indexer: reading \(int("files")) files again that Truffly reads better now (scans' words, SVGs)")
        case "pruned":
            log("indexer: \(int("files")) files under folders no longer chosen left the index")
        case "reindex":
            log("indexer: the model or settings changed, indexing everything again (was: \(event["from"] as? String ?? "?"))")
        case "cloud":
            // A download or eviction Truffly asked for (`fetchCloud`) isn't a change to index: the watcher ignores it.
            if let path = event["path"] as? String, let state = event["state"] as? String {
                notePreviewTransfer(path, state: state)
            }
        case "error":
            log("indexer: \(event["message"] as? String ?? "error")")
            update {
                if event["fatal"] as? Bool == true { $0.activity = .failed("Indexing stopped") }
                else if case .syncing = $0.activity { $0.activity = .idle }
            }
        default:
            break
        }
    }

    /// Events about the code index ("code": true).
    private func handleCode(_ event: [String: Any]) {
        func int(_ key: String) -> Int { event[key] as? Int ?? 0 }
        switch event["event"] as? String {
        case "sync":
            applyCounts(event)
            // New code is read right away only when the main index has nothing waiting; else it waits its turn.
            if int("new") > 0, int("pending") == 0 { update { $0.code.indexing = .init(done: 0, total: int("new")) } }
            log("code sync: \(int("added")) new · \(int("changed")) changed · \(int("moved")) moved · "
                + "\(int("removed")) removed · \(int("unchanged")) unchanged in \(int("ms")) ms")
        case "file":
            update { $0.code.indexing = .init(done: int("done"), total: int("total")) }
            refreshCodeSearcher(force: false)
        case "summary":
            let states = (event["states"] as? [String: Int] ?? [:]).sorted { $0.key < $1.key }
                .map { "\($0.value) \($0.key)" }.joined(separator: " · ")
            log("index: code: \(states) in \(int("ms")) ms")
            update { $0.code.indexing = nil }
            refreshCodeSearcher(force: true)
        case "missing":
            let folders = event["folders"] as? [String] ?? []
            let unreadable = event["unreadable"] as? [String] ?? []
            update {
                $0.code.missingRoots = folders
                $0.code.unreadableRoots = unreadable
            }
            if !folders.isEmpty { log("indexer: code folders not connected: \(folders.map(tildePath))") }
            if !unreadable.isEmpty { log("indexer: no access to code folders: \(unreadable.map(tildePath))") }
        case "stopped":
            log("indexer: skipped \(tildePath(event["path"] as? String ?? "?")): it \(event["why"] as? String ?? "")")
        case "pruned":
            log("indexer: \(int("files")) files under code folders no longer chosen left the code index")
        case "reindex":
            log("indexer: the model changed, the code index starts over")
        case "error":
            log("indexer: code: \(event["message"] as? String ?? "error")")
            if event["fatal"] as? Bool == true { update { $0.activity = .failed("Indexing stopped") } }
        default:
            break
        }
    }

    private func applyCounts(_ event: [String: Any]) {
        if let files = event["files"] as? Int {
            update {
                $0.files = files
                $0.searchable = event["searchable"] as? Int ?? 0
                $0.pending = event["pending"] as? Int ?? 0
                $0.vectors = event["vectors"] as? Int ?? 0
                $0.unfinished = event["unfinished"] as? Int ?? 0
            }
        }
        if let files = event["code_files"] as? Int {
            update {
                $0.code.files = files
                $0.code.searchable = event["code_searchable"] as? Int ?? 0
                $0.code.pending = event["code_pending"] as? Int ?? 0
                $0.code.vectors = event["code_vectors"] as? Int ?? 0
            }
        }
    }

    private func helperExited(status: Int32) {
        helper = nil
        helperInput = nil
        log("indexer: exited (\(status)) after \(ms(since: helperStarted))")
        update {
            if case .indexing = $0.activity { $0.activity = .idle }
            if case .finishing = $0.activity { $0.activity = .idle }
            if case .starting = $0.activity { $0.activity = .idle }
            if case .syncing = $0.activity { $0.activity = .idle }
            $0.code.indexing = nil
        }
        refreshSearcher(force: true)
        refreshCodeSearcher(force: true)
        returnFreedMemory()
        removeCodeIndexIfAsked()
        if restartHelper || startWanted {
            // The folders changed (a new helper with the new ones), or a start was asked while this one was stopping.
            restartHelper = false
            startWanted = false
            startHelper()
        } else if status == Self.stoppedOnFile {
            // Its watchdog ended it on a file whose reading ran away: the next one skips that file and goes on. Not
            // over and over, though, if something else is wrong.
            watchdogStops = watchdogStops.filter { Date().timeIntervalSince($0) < 600 } + [Date()]
            if watchdogStops.count <= 3 { startHelper() } else { log("indexer: stopped on files 4 times in 10 min") }
        } else if syncWantedAt != nil, status == 0 {
            // A sync asked for while it was on its way out still has to happen.
            startHelper()
        }
    }

    /// New vectors reach the panel when the DB actually changed. Refresh cadence adapts to reload cost (at least 2 s,
    /// or 10× the previous reload duration, and at least 10 s for indexes >= 100k vectors) so a large library never
    /// spends most of `searchQueue` reloading the same matrix during indexing.
    private func refreshSearcher(force: Bool) {
        let allowed = lock.withLock {
            guard force || Date() >= nextSearcherRefresh else { return false }
            nextSearcherRefresh = Date() + 2
            return true
        }
        guard allowed else { return }
        searchQueue.async { [self] in
            guard let searcher, searcher.vectorsLoaded else { return }
            let started = Date()
            let reloaded = (try? searcher.reloadIfChanged()) ?? false
            let elapsed = Date().timeIntervalSince(started)
            let minLarge = lock.withLock { minLargeReloadInterval }
            let wait = max(searcher.vectorCount >= 100_000 ? minLarge : 2.0, elapsed * 10.0)
            lock.withLock { nextSearcherRefresh = Date() + wait }
            if reloaded {
                log("engine: searcher reloaded, \(searcher.vectorCount) vectors in \(ms(since: started))")
            }
        }
    }

    /// New code vectors reach code search, as `refreshSearcher` does for the main index.
    private func refreshCodeSearcher(force: Bool) {
        let allowed = lock.withLock {
            guard force || Date() >= nextCodeRefresh else { return false }
            nextCodeRefresh = Date() + 2
            return true
        }
        guard allowed else { return }
        searchQueue.async { [self] in
            guard let codeSearcher, codeSearcher.vectorsLoaded else { return }
            let started = Date()
            _ = try? codeSearcher.reloadIfChanged()
            let elapsed = Date().timeIntervalSince(started)
            let minLarge = lock.withLock { minLargeReloadInterval }
            let wait = max(codeSearcher.vectorCount >= 100_000 ? minLarge : 2.0, elapsed * 10.0)
            lock.withLock { nextCodeRefresh = Date() + wait }
        }
    }

    /// Pause takes effect after the current batch (the helper finishes it and exits); Resume starts a new one.
    func setPaused(_ paused: Bool) {
        lock.withLock { self.paused = paused }
        update { $0.paused = paused }
        log(paused ? "indexing paused" : "indexing resumed")
        indexQueue.async { [self] in
            if paused { stopHelper() } else { startHelper() }
        }
    }

    /// From `IndexSchedule`: outside the set hours, when indexing may run again (the helper stops after its batch, as
    /// with Pause, and none starts till then; changes meanwhile are found by the first sync after); nil inside them.
    /// Pause is separate: neither undoes the other.
    func setHeldUntil(_ date: Date?) {
        lock.withLock { heldUntil = date }
        update { $0.heldUntil = date }
        indexQueue.async { [self] in
            if date != nil { if helper != nil { stopHelper() } } else { startHelper() }
        }
    }

    /// From `PowerPolicy`: power source, thermal state, or Low Power Mode changed.
    func setPowerSignals(_ signals: ResourceSignals) {
        updateResourceSignals {
            $0.isLowPowerMode = signals.isLowPowerMode
            $0.thermal = signals.thermal
            $0.onACPower = signals.onACPower
            $0.indexOnBattery = signals.indexOnBattery
        }
    }

    /// Updates memory pressure state from `DispatchSourceMemoryPressure`.
    private func setMemoryPressure(_ level: MemoryLevel) {
        updateResourceSignals { $0.memory = level }
    }

    /// Keeps background indexing yielded while the search panel is open.
    func setSearchActive(_ active: Bool) {
        updateResourceSignals { signals in
            searchPanelOpen = active
            signals.searchActive = searchPanelOpen || searchPulseActive
        }
    }

    /// Briefly yields background indexing after a search runs (covers `SearchWindow` queries without polling).
    private func pulseSearchActivity() {
        lock.withLock {
            searchPulseExit?.cancel()
            let exit = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.updateResourceSignals { signals in
                    self.searchPulseActive = false
                    signals.searchActive = self.searchPanelOpen
                }
            }
            searchPulseExit = exit
            indexQueue.asyncAfter(deadline: .now() + 2.0, execute: exit)
        }
        updateResourceSignals { signals in
            searchPulseActive = true
            signals.searchActive = true
        }
    }

    /// Applies a new `PerformanceMode` live (timers, reload cadence, helper pacing). Cache limits are applied by
    /// `AppController` on the main actor.
    func setPerformanceMode(_ mode: PerformanceMode) {
        let profile = mode.profile
        let change: (previous: ResourceDecision, current: ResourceDecision)? = lock.withLock {
            let previous = activeDecision
            performanceMode = mode
            if !hasCustomEncoderIdle { encoderIdleSeconds = profile.encoderIdleSeconds }
            if !hasCustomVectorIdle { vectorIdleSeconds = min(encoderIdleSeconds, profile.vectorIdleSeconds) }
            minLargeReloadInterval = profile.minReloadIntervalSeconds
            maxScoreWorkers = profile.maxScoreWorkers
            let current = ResourcePolicy.evaluate(resourceSignals, mode: mode)
            activeDecision = current
            return current == previous ? nil : (previous, current)
        }
        log("performance mode: \(mode.rawValue) (vectors \(Int(lock.withLock { vectorIdleSeconds })) s · "
            + "encoder \(Int(lock.withLock { encoderIdleSeconds })) s · reload >= \(Int(profile.minReloadIntervalSeconds)) s · "
            + "score workers <= \(profile.maxScoreWorkers))")
        searchQueue.async { [self] in
            let workers = lock.withLock { maxScoreWorkers }
            searcher?.setMaxScoreWorkers(workers)
            codeSearcher?.setMaxScoreWorkers(workers)
            if searcher?.vectorsLoaded == true || codeSearcher?.vectorsLoaded == true {
                scheduleVectorRelease()
            }
        }
        encoderQueue.async { [self] in
            if encoder != nil { scheduleIdleExit() }
        }
        guard let (previous, current) = change else { return }
        applyDecisionChange(previous: previous, current: current)
    }

    private func updateResourceSignals(_ mutate: (inout ResourceSignals) -> Void) {
        let change: (previous: ResourceDecision, current: ResourceDecision)? = lock.withLock {
            let previous = activeDecision
            mutate(&resourceSignals)
            let current = ResourcePolicy.evaluate(resourceSignals, mode: performanceMode)
            guard current != previous else { return nil }
            activeDecision = current
            return (previous, current)
        }
        guard let (previous, current) = change else { return }
        applyDecisionChange(previous: previous, current: current)
    }

    private func applyDecisionChange(previous: ResourceDecision, current: ResourceDecision) {
        if current.backfillBlocker != previous.backfillBlocker {
            update { $0.waitingFor = current.backfillBlocker }
        }
        indexQueue.async { [self] in
            if current.stopHelper {
                if helper != nil { stopHelper() }
                return
            }
            if helper != nil {
                if current.backfillBlocker != previous.backfillBlocker {
                    send(current.backfillBlocker == nil ? "backfill on" : "backfill off")
                }
                if current.throttleMs != previous.throttleMs {
                    send("throttle \(current.throttleMs)")
                }
            } else if (previous.backfillBlocker != nil && current.backfillBlocker == nil)
                        || (previous.stopHelper && !current.stopHelper) {
                startHelper()
            }
        }
    }

    private static func appendingHandle(_ url: URL) -> FileHandle {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return FileHandle.nullDevice }
        handle.seekToEndOfFile()
        return handle
    }

    // MARK: Search

    /// Hybrid search. Without a vector it's keyword-only (file names, OCR and document text), which is what the panel
    /// shows while the query encoder starts. Files that are gone (deleted since the last sync, or on a drive that's
    /// unplugged) are left out.
    /// `code`: the code index (its own folders), never anything else.
    /// `coalesce`: drops superseded searches of the same track (keyword vs meaning) while typing rapidly.
    func search(_ text: String, vector: QueryVector?, prefixLast: Bool, kinds: Set<FileKind>? = nil,
                limit: Int = 40, code: Bool = false, coalesce: Bool = false) async -> [SearchHit] {
        pulseSearchActivity()
        let isMeaning = vector != nil
        let requestID: UInt64 = coalesce ? lock.withLock {
            if isMeaning { newestMeaningID &+= 1; return newestMeaningID }
            newestKeywordID &+= 1; return newestKeywordID
        } : 0
        let isStale: @Sendable () -> Bool = { [weak self] in
            guard coalesce, let self else { return false }
            return self.lock.withLock {
                isMeaning ? self.newestMeaningID != requestID : self.newestKeywordID != requestID
            }
        }
        if code {
            return await searchCode(text, vector: vector, prefixLast: prefixLast, limit: limit, isStale: isStale)
        }
        return await withCheckedContinuation { continuation in
            searchQueue.async { [self] in
                if isStale() { return continuation.resume(returning: []) }
                var values = vector?.values
                if let vector, let indexed = searcher?.vectorSource, indexed != vector.source {
                    if !warnedAboutSource {
                        log("meaning search is off: the index was built with \(indexed), the encoder is \(vector.source)")
                        warnedAboutSource = true
                    }
                    values = nil
                }
                let hits = try? searcher?.search(text, queryVector: values, kinds: kinds, limit: limit,
                                                 prefixLast: prefixLast, isCancelled: isStale)
                if searcher?.vectorsLoaded == true { scheduleVectorRelease() }
                if isStale() { return continuation.resume(returning: []) }
                let (chosen, excluded, types): ([URL], [URL], Set<String>) = lock.withLock {
                    (self.roots, self.excluded, Set(self.excludedTypes))
                }
                let folders = FolderSelection.indexPaths(chosen.map(\.path))
                let skipped = FolderSelection.indexPaths(excluded.map(\.path))
                continuation.resume(returning: (hits ?? []).filter { hit in
                    FolderSelection.isSearched(hit.path, folders: folders, skipped: skipped)
                        && !types.contains((hit.path as NSString).pathExtension.lowercased())
                        && FileManager.default.fileExists(atPath: hit.path)
                })
            }
        }
    }

    /// Single-pass search returning both the filtered hits and strong-match counts per `FileKind` across all kinds.
    func searchWithCounts(_ text: String, vector: QueryVector?, prefixLast: Bool, kinds: Set<FileKind>? = nil,
                          limit: Int = 120, coalesce: Bool = false) async -> (hits: [SearchHit], counts: [FileKind: Int]) {
        pulseSearchActivity()
        let isMeaning = vector != nil
        let requestID: UInt64 = coalesce ? lock.withLock {
            if isMeaning { newestMeaningID &+= 1; return newestMeaningID }
            newestKeywordID &+= 1; return newestKeywordID
        } : 0
        let isStale: @Sendable () -> Bool = { [weak self] in
            guard coalesce, let self else { return false }
            return self.lock.withLock {
                isMeaning ? self.newestMeaningID != requestID : self.newestKeywordID != requestID
            }
        }
        return await withCheckedContinuation { continuation in
            searchQueue.async { [self] in
                if isStale() { return continuation.resume(returning: ([], [:])) }
                var values = vector?.values
                if let vector, let indexed = searcher?.vectorSource, indexed != vector.source {
                    if !warnedAboutSource {
                        log("meaning search is off: the index was built with \(indexed), the encoder is \(vector.source)")
                        warnedAboutSource = true
                    }
                    values = nil
                }
                let result: (hits: [SearchHit], counts: [FileKind: Int]) =
                    (try? searcher?.searchWithCounts(text, queryVector: values, kinds: kinds, limit: limit,
                                                     prefixLast: prefixLast, isCancelled: isStale)) ?? ([], [:])
                if searcher?.vectorsLoaded == true { scheduleVectorRelease() }
                if isStale() { return continuation.resume(returning: ([], [:])) }
                let (chosen, excluded, types): ([URL], [URL], Set<String>) = lock.withLock {
                    (self.roots, self.excluded, Set(self.excludedTypes))
                }
                let folders = FolderSelection.indexPaths(chosen.map(\.path))
                let skipped = FolderSelection.indexPaths(excluded.map(\.path))
                let filtered = result.hits.filter { hit in
                    FolderSelection.isSearched(hit.path, folders: folders, skipped: skipped)
                        && !types.contains((hit.path as NSString).pathExtension.lowercased())
                        && FileManager.default.fileExists(atPath: hit.path)
                }
                continuation.resume(returning: (filtered, result.counts))
            }
        }
    }

    private func searchCode(_ text: String, vector: QueryVector?, prefixLast: Bool, limit: Int,
                            isStale: @escaping @Sendable () -> Bool) async -> [SearchHit] {
        await withCheckedContinuation { continuation in
            searchQueue.async { [self] in
                if isStale() { return continuation.resume(returning: []) }
                let (chosen, excluded) = lock.withLock { (codeRoots, codeExcluded) }
                let roots = FolderSelection.indexPaths(chosen.map(\.path))
                let skipped = FolderSelection.indexPaths(excluded.map(\.path))
                guard !roots.isEmpty, let codeSearcher else { return continuation.resume(returning: []) }
                var values = vector?.values
                if let vector, let indexed = codeSearcher.vectorSource, indexed != vector.source { values = nil }
                let hits = (try? codeSearcher.search(text, queryVector: values, limit: limit, prefixLast: prefixLast,
                                                     isCancelled: isStale)) ?? []
                if codeSearcher.vectorsLoaded { scheduleVectorRelease() }
                if isStale() { return continuation.resume(returning: []) }
                continuation.resume(returning: hits.filter { hit in
                    FolderSelection.isSearched(hit.path, folders: roots, skipped: skipped)
                        && FileManager.default.fileExists(atPath: hit.path)
                })
            }
        }
    }

    /// The text of the part of a file a hit points at (a document's passage, a page, a stretch of code), for the
    /// preview.
    func text(ofSegment id: Int64, code: Bool = false) async -> String? {
        await withCheckedContinuation { continuation in
            searchQueue.async { [self] in
                continuation.resume(returning: (try? (code ? codeSearcher : searcher)?.text(ofSegment: id)) ?? nil)
            }
        }
    }

    // MARK: Index overview (main window)

    /// What's indexed under one folder.
    struct RootSummary: Sendable, Identifiable {
        let path: String
        var missing = false
        var unreadable = false
        var files = 0, indexed = 0, pending = 0, failed = 0, skipped = 0
        var unfinished = 0   // long files searchable but still being read (counted in `indexed` too)
        var kinds: [FileKind: Int] = [:]
        /// Why the skipped files were skipped once read ("no text", "silent or shorter than 2 s"), by reason.
        var skippedReasons: [String: Int] = [:]
        /// What the last sync never queued from this folder, by reason (the crawl's `leftOut`).
        var leftOut: [String: Int] = [:]
        var leftOutCount: Int { leftOut.values.reduce(0, +) }
        /// Files only in the cloud under this folder (the crawl's `cloudOnly`), read or not.
        var cloudOnly = 0
        var id: String { path }
    }

    /// What's indexed under each folder; `code`: each code folder, in the code index.
    func rootSummaries(code: Bool = false) async -> [RootSummary] {
        await withCheckedContinuation { continuation in
            searchQueue.async { [self] in
                let (unreadable, leftOut, cloudOnly) = lock.withLock {
                    (Set(code ? status.code.unreadableRoots : status.unreadableRoots), code ? [:] : status.leftOut,
                     code ? [:] : status.cloudOnly)
                }
                let store = code ? codeStore : searchStore
                let summaries = lock.withLock { code ? codeRoots : roots }.map { root -> RootSummary in
                    var summary = RootSummary(path: root.path, missing: !AppSettings.isFolder(root),
                                              unreadable: unreadable.contains(root.path))
                    summary.leftOut = leftOut[root.path] ?? leftOut[FolderSelection.realPath(root.path)] ?? [:]
                    summary.cloudOnly = cloudOnly[root.path] ?? cloudOnly[FolderSelection.realPath(root.path)] ?? 0
                    for file in (try? store?.files(under: [root.path])) ?? [] {
                        summary.files += 1
                        summary.kinds[file.kind, default: 0] += 1
                        switch file.state {
                        case "done": summary.indexed += 1
                        case "partial":
                            summary.indexed += 1
                            summary.unfinished += 1
                        case "pending": summary.pending += 1
                        case "failed": summary.failed += 1
                        default:
                            summary.skipped += 1
                            summary.skippedReasons[file.detail ?? "not read", default: 0] += 1
                        }
                    }
                    return summary
                }
                continuation.resume(returning: summaries)
            }
        }
    }

    /// Bytes on disk: the database and its write-ahead log.
    var indexSize: Int64 {
        IndexStore.size(of: indexDirectory.appendingPathComponent(IndexStore.mainFile))
    }

    /// The code index's bytes on disk (0 without code search).
    var codeIndexSize: Int64 {
        IndexStore.size(of: indexDirectory.appendingPathComponent(IndexStore.codeFile))
    }

    // MARK: Query encoder

    /// Gets meaning search ready as the panel opens: starts the query encoder (~0.35 s cold) and loads the vectors
    /// on a dedicated background connection so keyword-only typing on `searchQueue` is never blocked by vector loading.
    func prewarm() {
        encoderQueue.async { [self] in
            encoderFailed = false   // opening the panel is a fresh chance
            if runningEncoder() != nil { scheduleIdleExit() }
        }
        searchQueue.async { [self] in
            guard let searcher else { return }
            if searcher.vectorsLoaded {
                scheduleVectorRelease()
                return
            }
            let generation: UInt64? = lock.withLock {
                guard !preloadInFlight else { return nil }
                preloadInFlight = true
                return loadGeneration
            }
            guard let generation else { return }
            let directory = indexDirectory
            let snapshotWorkers = lock.withLock { maxScoreWorkers }
            preloadQueue.async { [weak self] in
                let started = Date()
                let result = Result { try Searcher.loadSnapshot(directory: directory, maxWorkers: snapshotWorkers) }
                guard let self else { return }
                self.searchQueue.async { [self] in
                    let stillWanted = self.lock.withLock {
                        self.preloadInFlight = false
                        return self.loadGeneration == generation
                    }
                    guard stillWanted, let searcher = self.searcher, !searcher.vectorsLoaded else { return }
                    switch result {
                    case .success(let snapshot):
                        searcher.apply(snapshot)
                        self.scheduleVectorRelease()
                        log("engine: \(searcher.vectorCount) vectors loaded in \(ms(since: started))")
                    case .failure(let error):
                        log("can't load vectors: \(error)")
                    }
                }
            }
        }
    }

    /// Embeds what's typed so far, right away, and caches it. The panel calls this on every keystroke: the GPU stays
    /// awake (after even 150 ms idle a query takes ~19 ms instead of ~6), and when typing pauses the vector is
    /// usually ready. Skipped when newer text arrives before its turn.
    func embedAhead(_ text: String, code: Bool = false) {
        let text = SearchFilter.parse(text).query
        let key = Self.cacheKey(text, code: code)
        lock.withLock { newestTyped = key }
        guard !text.isEmpty else { return }
        encoderQueue.async { [self] in
            guard lock.withLock({ newestTyped }) == key else { return }
            _ = vector(for: text, code: code)
        }
    }

    /// A query's vector depends on its prompt: a search of code (`Prompts.codeQuery`) or of everything else.
    private static func cacheKey(_ text: String, code: Bool) -> String { code ? "code\u{0}" + text : text }

    /// The query's vector, or nil when the encoder can't run (keyword results still work). Also nil, at once, for
    /// text that's no longer the newest typed: its results would be thrown away.
    func embedQuery(_ text: String, code: Bool = false) async -> QueryVector? {
        let text = SearchFilter.parse(text).query
        guard !text.isEmpty else { return nil }
        let key = Self.cacheKey(text, code: code)
        return await withCheckedContinuation { continuation in
            encoderQueue.async { [self] in
                if vectorCache.value(for: key) == nil, let newest = lock.withLock({ newestTyped }), newest != key {
                    return continuation.resume(returning: nil)
                }
                continuation.resume(returning: vector(for: text, code: code))
            }
        }
    }

    private func vector(for text: String, code: Bool) -> QueryVector? {
        let key = Self.cacheKey(text, code: code)
        if let cached = vectorCache.value(for: key) { return cached }
        guard let worker = runningEncoder() else { return nil }
        defer { scheduleIdleExit() }
        do {
            let values = try worker.embedTexts([code ? Prompts.codeQuery(text) : Prompts.query(text)]).first ?? []
            let vector = QueryVector(values: values, source: worker.info.vectorSource)
            vectorCache.set(vector, for: key)
            return vector
        } catch {
            log("encoder: \(error)")
            stopEncoder()   // the next query starts a new one
            return nil
        }
    }

    private func runningEncoder() -> EmbeddingWorker? {
        if let encoder { return encoder }
        guard !encoderFailed else { return nil }
        let python = try? WorkerConfig.fromEnvironment()
        // Still downloading: no meaning search yet, which isn't a failure.
        guard python != nil || FileManager.default.fileExists(
            atPath: modelsDirectory.appendingPathComponent(ModelFiles.text.name).path) else { return nil }
        update { $0.encoder = .starting }
        let started = Date()
        do {
            // The bundled helper runs the model (`digup worker`); in dev runs DIGUP_WORKER_DIR swaps in another worker.
            var config = python ?? .helper(Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/truffly"))
            config.environment["TRUFFLY_MODELS"] = modelsDirectory.path
            config.log = indexDirectory.appendingPathComponent("worker-query.log")
            config.qos = .userInitiated
            let worker = try EmbeddingWorker(config, textOnly: true)
            encoder = worker
            log("encoder: ready in \(ms(since: started)) (model load and warm-up \(worker.info.loadSeconds ?? 0) s)")
            update { $0.encoder = .ready }
            return worker
        } catch {
            encoderFailed = true
            log("encoder: can't start: \(error)")
            update { $0.encoder = .unavailable }
            return nil
        }
    }

    /// The encoder exits after `encoderIdleSeconds` without a query (its ~0.25 GB goes back to the system), and the
    /// vectors go with it; keyword search keeps working, and the next panel open brings both back.
    private func scheduleIdleExit() {
        encoderIdleExit?.cancel()
        let timeout = lock.withLock { encoderIdleSeconds }
        let exit = DispatchWorkItem { [self] in
            guard encoder != nil else { return }
            log("encoder: idle for \(Int(timeout)) s, stopping")
            stopEncoder()
            searchQueue.async { [self] in
                _ = self.releaseVectorsIfLoaded()
            }
        }
        encoderIdleExit = exit
        encoderQueue.asyncAfter(deadline: .now() + timeout, execute: exit)
    }

    private func stopEncoder() {
        encoder?.close()
        encoder = nil
        vectorCache.removeAll()
        encoderIdleExit?.cancel()
        encoderIdleExit = nil
        update { $0.encoder = .stopped }
    }
}

/// Recent query vectors by text: retyping or going back to an earlier query costs nothing.
nonisolated struct QueryVectorCache {
    let limit: Int
    private var vectors: [String: Engine.QueryVector] = [:]
    private var order: [String] = []

    init(limit: Int) {
        self.limit = limit
    }

    /// Recent query vectors by text (LRU): retyping or going back to an earlier query costs nothing.
    mutating func value(for text: String) -> Engine.QueryVector? {
        guard let value = vectors[text] else { return nil }
        if let idx = order.firstIndex(of: text), idx != order.count - 1 {
            order.remove(at: idx)
            order.append(text)
        }
        return value
    }

    mutating func set(_ value: Engine.QueryVector, for text: String) {
        if let idx = order.firstIndex(of: text) {
            order.remove(at: idx)
        }
        vectors[text] = value
        order.append(text)
        if order.count > limit { vectors[order.removeFirst()] = nil }
    }

    mutating func removeAll() {
        vectors = [:]
        order = []
    }
}

/// Hands pages that malloc has freed back to the OS. A crawl or an indexing batch leaves megabytes of freed but still
/// dirty pages, which count against the app's footprint until something else asks for memory.
nonisolated func returnFreedMemory() {
    malloc_zone_pressure_relief(nil, 0)
}
