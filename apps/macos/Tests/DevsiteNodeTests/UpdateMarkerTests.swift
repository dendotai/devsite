// The marker the node writes before the updater installs (ADR 0008), which its start after the update reads.
@testable import DevsiteNode
import Foundation
import Testing

@Test func `the node writes the marker in devsite's Application Support folder before it installs`() {
    let home = NSTemporaryDirectory() + "update-marker-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: home) }
    let env = ["DEVSITE_USER_HOME": home]
    #expect(!hasUpdateMarker(env))
    writeUpdateMarker(env)
    #expect(FileManager.default.fileExists(atPath: "\(home)/Library/Application Support/devsite/update-installed"))
    #expect(hasUpdateMarker(env))
}
