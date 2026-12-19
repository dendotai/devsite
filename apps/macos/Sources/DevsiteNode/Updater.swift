// The updater the node runs (ADR 0008): Sparkle in a published build (Sources/DevsiteUpdater), a stand-in in a test build.
import DevsiteMachine
import Foundation

/// Sparkle needs the main thread, where the node's run loop runs.
@preconcurrency @MainActor
package protocol NodeUpdater: Sendable {
    /// Starts the checks of the feed, about once a day.
    func start()
    /// Checks the feed now, as when a project registers with a newer devsite.
    func checkNow()
}

/// Makes the node's updater. installing: runs before an update replaces the app; restart: ends the node once the update is installed, so the new node starts.
package typealias MakeUpdater = @Sendable (
    _ installing: @escaping @Sendable () -> Void, _ restart: @escaping @Sendable () -> Void,
) -> any NodeUpdater

/// A test build's updater: it writes `start` to a file, then `check` for each check, so a test reads what the node asked of it.
package final class RecordingUpdater: NodeUpdater {
    let log: String

    package nonisolated init(log: String) {
        self.log = log
    }

    package func start() {
        FileManager.default.createFile(atPath: log, contents: Data("start\n".utf8))
    }

    package func checkNow() {
        appendText("check\n", to: log)
    }
}
