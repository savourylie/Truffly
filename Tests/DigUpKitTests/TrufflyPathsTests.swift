#if os(macOS)
import DigUpKit
import Foundation
import Testing

@Test func trufflyDoesNotReuseDigUpStorage() {
    let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Truffly")
    #expect(AppPaths.applicationSupport.path == root.path)
    #expect(ModelFiles.installed.path == root.appendingPathComponent("Models").path)
}
#endif
