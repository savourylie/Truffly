import Foundation
import Testing
@testable import DigUpKit

@Suite struct DigUpImportTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUpImportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func detectsAndCopiesCompatibleIndexWithoutTouchingSource() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceDir = root.appendingPathComponent("DigUp/index.noindex", isDirectory: true)
        let targetDir = root.appendingPathComponent("Truffly/index.noindex", isDirectory: true)
        let sourceStore = try IndexStore(directory: sourceDir)
        try sourceStore.setMeta("test.marker", "from-digup")
        try Data("{\"ocr\":1}".utf8).write(to: sourceDir.appendingPathComponent("costs.json"))

        let detected = DigUpImport.detect(sourceDirectory: sourceDir, targetDirectory: targetDir, readDefaults: false)
        #expect(detected != nil)
        #expect(detected?.isCompatible == true)
        #expect(detected?.costsFile != nil)

        try DigUpImport.copyIndex(from: #require(detected), to: targetDir)

        #expect(FileManager.default.fileExists(atPath: sourceDir.appendingPathComponent("index.sqlite").path))
        #expect(FileManager.default.fileExists(atPath: targetDir.appendingPathComponent("index.sqlite").path))
        #expect(FileManager.default.fileExists(atPath: targetDir.appendingPathComponent("costs.json").path))

        let copied = try IndexStore(directory: targetDir)
        #expect(try copied.meta("test.marker") == "from-digup")
        #expect(try sourceStore.meta("test.marker") == "from-digup")
    }

    @Test func refusesNewerSchemaVersion() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceDir = root.appendingPathComponent("DigUp/index.noindex", isDirectory: true)
        let targetDir = root.appendingPathComponent("Truffly/index.noindex", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let db = try Database(path: sourceDir.appendingPathComponent("index.sqlite").path)
        try db.execute("PRAGMA user_version = \(IndexStore.schemaVersion + 1)")

        let detected = DigUpImport.detect(sourceDirectory: sourceDir, targetDirectory: targetDir, readDefaults: false)
        #expect(detected != nil)
        #expect(detected?.isCompatible == false)
        #expect(throws: DigUpImport.ImportError.self) {
            try DigUpImport.copyIndex(from: #require(detected), to: targetDir)
        }
    }

    @Test func returnsNilForSameDirectory() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try IndexStore(directory: root)
        #expect(DigUpImport.detect(sourceDirectory: root, targetDirectory: root, readDefaults: false) == nil)
    }
}
