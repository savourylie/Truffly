import Foundation

/// File Provider changes the resident state without changing the indexed contents.
/// Keep a short history on the watch queue, independent of the helper's lifetime.
package struct CloudChanges: Sendable {
    private struct Transfer: Sendable {
        let before: FileInfo
        var expires: Date
    }
    private var transfers: [String: Transfer] = [:]
    private var pruneAt = Date.distantPast
    private var pending = Set<String>()

    package init() {}

    package mutating func record(_ path: String, state: String, now: Date = Date()) {
        if now >= pruneAt {
            transfers = transfers.filter { $0.value.expires >= now }
            pruneAt = now.addingTimeInterval(30)
        }
        if state == "downloading", let info = FileSystem.info(of: path) {
            // The maximum download timeout is ten minutes.
            transfers[path] = Transfer(before: info, expires: now.addingTimeInterval(610))
        } else if state == "evicted" || state == "failed" || state == "evict failed" {
            transfers[path]?.expires = now.addingTimeInterval(30)
        }
    }

    private func isTransfer(_ path: String, now: Date) -> Bool {
        guard let transfer = transfers[path], transfer.expires >= now,
              let current = FileSystem.info(of: path) else { return false }
        let before = transfer.before
        return current.isRegular && before.device == current.device && before.inode == current.inode
            && before.size == current.size && before.mtime == current.mtime
    }

    /// Keep real edits across a burst. A later download event must not cancel them.
    package mutating func enqueue(_ paths: [String], now: Date = Date()) -> Bool {
        let changes = paths.filter { !isTransfer($0, now: now) }
        pending.formUnion(changes)
        return !changes.isEmpty
    }

    package mutating func needsSync(now: Date = Date()) -> Bool {
        defer { pending.removeAll(keepingCapacity: true) }
        return pending.contains { !isTransfer($0, now: now) }
    }
}
