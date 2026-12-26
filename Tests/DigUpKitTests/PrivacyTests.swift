import Foundation
import Testing
@testable import DigUpKit

@Suite struct PrivacyTests {
    @Test func modelRedirects() throws {
        for host in ["huggingface.co", "cdn-lfs.hf.co", "cas-bridge.xethub.hf.co"] {
            #expect(FileFetcher.allowsRedirect(to: try #require(URL(string: "https://\(host)/model?signature=test"))))
        }
        for address in ["http://huggingface.co", "https://huggingface.co.example.org", "https://evilhf.co",
                        "https://user@huggingface.co", "https://huggingface.co:8443", "file:///tmp/model"] {
            #expect(!FileFetcher.allowsRedirect(to: try #require(URL(string: address))))
        }
    }

    @Test func modelIntegrity() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = ModelFiles.File(name: "fixture", bytes: 3,
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(!ModelFiles.matches(file, at: url))
        try Data("abc".utf8).write(to: url)
        #expect(ModelFiles.matches(file, at: url))
        for invalid in ["abd", "ab", "abcd"] {
            try Data(invalid.utf8).write(to: url)
            #expect(!ModelFiles.matches(file, at: url))
        }
    }

    #if os(macOS)
    @Test func newIndexIsPrivate() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try IndexStore(directory: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
    }
    #endif
}
