#if os(macOS)
import Foundation
import Testing
@testable import DigUpKit

extension CloudFilesTests {
    @Test func prefetchedBatchesKeepThumbnailsAfterEviction() throws {
        let source = ImageTests.pictures.appendingPathComponent("pattern-o6.jpg")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let photos = (0..<24).map { root.appendingPathComponent("\($0).jpg") }
        for photo in photos { try FileManager.default.copyItem(at: source, to: photo) }
        let store = try IndexStore(directory: folder)
        var options = IndexOptions()
        options.fetchCloud = true
        let indexer = try Indexer(store: store, options: options) { FakeEmbedder() }
        let provider = ParallelProvider()
        indexer.cloud.access = provider
        try CloudThumbnails.enable(true, in: folder)
        _ = try indexer.sync([root])
        _ = try indexer.run()
        #expect(provider.downloads == photos.count)
        #expect(provider.evictions == photos.count)
        #expect(provider.outstanding.isEmpty)
        let cache = try CloudThumbnails(directory: folder)
        for photo in photos { #expect(try cache.data(for: photo.path) != nil) }
    }

    @Test func parallelFillDrainsOnStopAndResumesOnlyMissingFiles() throws {
        let source = ImageTests.pictures.appendingPathComponent("pattern-o6.jpg")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for i in 0..<40 {
            try FileManager.default.copyItem(at: source, to: root.appendingPathComponent("\(i).jpg"))
        }
        let store = try IndexStore(directory: folder)
        let indexer = try Indexer(store: store, options: IndexOptions()) { FakeEmbedder() }
        _ = try indexer.sync([root])
        _ = try indexer.run()
        let cache = try CloudThumbnails(directory: folder)
        let reader = CloudReader()
        let provider = ParallelProvider()
        reader.access = provider
        try CloudThumbnails.enable(true, in: folder)
        let estimate = try cache.estimate(roots: [root.path], reader: reader)
        #expect(estimate.files == 40)
        let photoSize = try Data(contentsOf: source).count
        #expect(estimate.bytes == Int64(photoSize) * 40)
        #expect(try cache.estimate(roots: [root.path], excludedTypes: ["jpg"], reader: reader).files == 0)
        #expect(try cache.estimate(roots: [root.deletingLastPathComponent().path], excluded: [root.path], reader: reader).files == 0)
        #expect(provider.downloads == 0)
        let first = try cache.fill(roots: [root.path], reader: reader, activity: { _, _ in }) { count in
            if count == 2 { try? CloudThumbnails.enable(false, in: self.folder) }
        }
        #expect(first == 2)
        #expect(provider.outstanding.isEmpty)
        #expect(provider.downloads == provider.evictions)
        let previous = provider.downloads
        try CloudThumbnails.enable(true, in: folder)
        #expect(try cache.estimate(roots: [root.path], reader: reader).files == 38)
        #expect(provider.downloads == previous)
        let rest = try cache.fill(roots: [root.path], reader: reader, activity: { _, _ in }, progress: { _ in })
        #expect(rest == 38)
        #expect(try cache.estimate(roots: [root.path], reader: reader).files == 0)
        #expect(provider.downloads == previous + rest)
        #expect(provider.peak > 1 && provider.peak <= 12)
        #expect(provider.peakFiles <= 24)
        #expect(provider.outstanding.isEmpty)
        #expect(provider.downloads == provider.evictions)

        try cache.clear()
        let files = try store.files(under: [root.path]).sorted { $0.id < $1.id }
        provider.unavailable = files[0].path
        var saved = 0
        do {
            _ = try cache.fill(roots: [root.path], reader: reader, activity: { _, _ in }) { saved = $0 }
            Issue.record("Expected a summary of skipped downloads")
        } catch let error as Database.Failure {
            #expect(error.message.contains("Could not download 1"))
        }
        #expect(saved == 39)
        #expect(provider.attempts == 4)
        provider.attempts = 0
        provider.recoverAfter = 2
        let recovered = try cache.fill(roots: [root.path], reader: reader, activity: { _, _ in }, progress: { _ in })
        #expect(recovered == 1)
        #expect(provider.attempts == 3)
        #expect(try cache.data(for: files[0].path) != nil)
        #expect(provider.outstanding.isEmpty)
        #expect(provider.downloads == provider.evictions)
    }

    @Test func thumbnailsFollowCloudFilesOnly() throws {
        let source = ImageTests.pictures.appendingPathComponent("pattern-o6.jpg")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let photo = root.appendingPathComponent("cloud.jpg")
        let local = root.appendingPathComponent("local.jpg")
        let pdf = root.appendingPathComponent("cloud.pdf")
        try TextPDF.write([String(repeating: "Example page ", count: 20)], to: pdf)
        for target in [photo, local] { try FileManager.default.copyItem(at: source, to: target) }
        let store = try IndexStore(directory: folder)
        var options = IndexOptions()
        options.fetchCloud = true
        let indexer = try Indexer(store: store, options: options) { FakeEmbedder() }
        let access = FakeCloudAccess(dataless: [photo.path, pdf.path])
        indexer.cloud.access = access
        #expect(!CloudThumbnails.enabled(in: folder))
        try CloudThumbnails.enable(true, in: folder)
        _ = try indexer.sync([root])
        _ = try indexer.run()
        let cache = try CloudThumbnails(directory: folder)
        #expect(try cache.data(for: local.path) == nil)
        #expect(try cache.data(for: pdf.path) != nil)
        let bytes = try #require(try cache.data(for: photo.path))
        let output = folder.appendingPathComponent("result.jpg")
        try bytes.write(to: output)
        let decoded = try ImageTests.decode(output.path)
        #expect(decoded.height == 256)
        #expect(decoded.quadrants == ["B", "R", "Y", "G"])
        #expect(Set(access.evicted) == [photo.path, pdf.path])
        try CloudThumbnails.enable(false, in: folder)
        #expect(try cache.data(for: photo.path) == nil)
        try CloudThumbnails.enable(true, in: folder)
        try Data([1, 2]).write(to: photo)
        #expect(try cache.data(for: photo.path) == nil)
        try FileManager.default.removeItem(at: pdf)
        _ = try indexer.sync([root])
        let db = try Database(path: folder.appendingPathComponent("thumbnails.sqlite").path)
        try db.query("SELECT count(*) FROM previews") { row in #expect(row.int(0) == 0) }
    }

    @Test func videoPreviewUsesOneFrame() async throws {
        let data = try #require(try await CloudThumbnails.videoPreview(VideoTests.shots, folder: folder))
        let output = folder.appendingPathComponent("result.jpg")
        try data.write(to: output)
        let frame = try ImageTests.decode(output.path)
        #expect(frame.width <= 256)
        #expect(frame.quadrants.first == "R")
    }

    /// A disposable folder containing a single uploaded, evicted photo.jpg.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DIGUP_TEST_THUMB_ROOT"] != nil))
    func cloudThumbnailRoundTrip() throws {
        let path = try #require(ProcessInfo.processInfo.environment["DIGUP_TEST_THUMB_ROOT"])
        let source = URL(fileURLWithPath: path)
        let photo = source.appendingPathComponent("photo.jpg")
        try #require(!photo.canPreviewLocally)
        let store = try IndexStore(directory: folder)
        var options = IndexOptions()
        options.fetchCloud = true
        let indexer = try Indexer(store: store, options: options) { FakeEmbedder() }
        try CloudThumbnails.enable(true, in: folder)
        _ = try indexer.sync([source])
        _ = try indexer.run()
        let cache = try CloudThumbnails(directory: folder)
        func vector() throws -> Data? {
            var data: Data?
            try store.db.query("SELECT vec FROM segments WHERE vec IS NOT NULL") { data = $0.blob(0) }
            return data
        }
        let before = try #require(try vector())
        func checkPreview() throws {
            let bytes = try #require(try cache.data(for: photo.path))
            let url = folder.appendingPathComponent("check.jpg")
            try bytes.write(to: url)
            let image = try ImageTests.decode(url.path)
            #expect(image.height == 256)
            #expect(image.quadrants == ["B", "R", "Y", "G"])
        }
        try checkPreview()
        func indexedAt() throws -> Double {
            var value = 0.0
            try store.db.query("SELECT indexed_at FROM files WHERE path=?", [.text(photo.path)]) { value = $0.double(0) }
            return value
        }
        let modified = try indexedAt()
        #expect(!photo.canPreviewLocally)
        try cache.clear()
        #expect(try cache.data(for: photo.path) == nil)
        func fill() throws -> Int {
            try cache.fill(roots: [path], activity: { _, _ in }, progress: { _ in })
        }
        let excluded = try cache.fill(roots: [path], excludedTypes: ["jpg"], activity: { _, _ in
            Issue.record("An excluded file should not be downloaded")
        }, progress: { _ in })
        #expect(excluded == 0)
        #expect(try fill() == 1)
        try checkPreview()
        #expect(try vector() == before)
        #expect(try indexedAt() == modified)
        #expect(try fill() == 0)
        #expect(!photo.canPreviewLocally)
    }
}
#endif
