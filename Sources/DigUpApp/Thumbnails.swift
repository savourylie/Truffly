import AppKit
import DigUpKit
import QuickLookThumbnailing

/// Result thumbnails from Quick Look (the system caches them across apps). Rows ask only when SwiftUI creates them,
/// so only visible rows cost anything, and the cache is dropped when the panel closes to keep the idle app small.
final class Thumbnails {
    static let shared = Thumbnails()
    private let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 32 << 20
        return cache
    }()
    private var inFlight = 0
    private var waiters: [() -> Void] = []

    /// Keyed by size too: the panel's 44 pt rows and the main window's grid ask for different ones.
    func cached(_ url: URL, side: CGFloat) -> NSImage? {
        cache.object(forKey: "\(Int(side)) \(url.path)" as NSString)
    }

    func load(_ url: URL, side: CGFloat, scale: CGFloat) async -> NSImage? {
        if let image = cached(url, side: side) { return image }
        guard url.canPreviewLocally else { return await Self.cloudImage(url) }
        inFlight += 1
        defer {
            inFlight -= 1
            if inFlight == 0 { notifyIdle() }
        }
        guard let cgImage = await Self.generate(url, side: side, scale: scale) else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: CGFloat(cgImage.width) / scale,
                                                           height: CGFloat(cgImage.height) / scale))
        cache.setObject(image, forKey: "\(Int(side)) \(url.path)" as NSString,
                        cost: cgImage.bytesPerRow * cgImage.height)
        return image
    }

    /// Nonisolated: Quick Look calls back on its own queue, and a closure made on the main actor would assert there.
    private nonisolated static func generate(_ url: URL, side: CGFloat, scale: CGFloat) async -> CGImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: scale,
                                                   representationTypes: .thumbnail)
        return await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                continuation.resume(returning: representation?.cgImage)
            }
        }
    }

    func applyLimits(countLimit: Int, totalCostLimit: Int) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
    }

    func clear() {
        cache.removeAllObjects()
    }

    /// Runs `body` once no thumbnail is loading (or after `timeout`), for debug snapshots.
    func whenIdle(timeout: TimeInterval, _ body: @escaping () -> Void) {
        var done = false
        let once = {
            guard !done else { return }
            done = true
            body()
        }
        if inFlight == 0 {
            // Give rows that just appeared a moment to ask for theirs.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return once() }
                if self.inFlight == 0 { once() } else { self.waiters.append(once) }
            }
        } else {
            waiters.append(once)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { once() }
    }

    private func notifyIdle() {
        let pending = waiters
        waiters = []
        pending.forEach { $0() }
    }
}

/// Serialize cache reads off the main thread. Never ask Quick Look to open a placeholder.
private actor PreviewReader {
    private var store: CloudThumbnails?

    func bytes(_ path: String, directory: URL) -> Data? {
        guard CloudThumbnails.enabled(in: directory) else { return nil }
        if store == nil { store = try? CloudThumbnails(directory: directory) }
        return try? store?.data(for: path)
    }
}

extension Thumbnails {
    private static let reader = PreviewReader()

    static func cloudImage(_ url: URL) async -> NSImage? {
        guard let directory = Estimates.indexDirectory,
              let data = await reader.bytes(url.path, directory: directory) else { return nil }
        return NSImage(data: data)
    }
}
