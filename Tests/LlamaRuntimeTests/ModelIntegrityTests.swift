import DigUpKit
import Foundation
import Testing
@testable import LlamaRuntime

@Test func rejectsInvalidModelBeforeLoadingBackend() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("invalid".utf8).write(to: url)
    do {
        _ = try LlamaEmbedder(models: LlamaModels(text: url, media: nil), textOnly: true)
        Issue.record("Loaded an invalid text model")
    } catch WorkerError.failed(let message) {
        #expect(message.contains("verification failed"))
        #expect(!message.contains(url.path))
    }
}
