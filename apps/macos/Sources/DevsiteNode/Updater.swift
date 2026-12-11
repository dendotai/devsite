// The updater the node runs (ADR 0008): Sparkle in a published build (Sources/DevsiteUpdater), a stand-in in a test build.
import Foundation

/// Sparkle needs the main thread, where the node's run loop runs.
@preconcurrency @MainActor
public protocol NodeUpdater {
    /// Starts the checks of the feed, about once a day. `restart` ends the node once an update is installed, so the new node starts.
    func start(restart: @escaping () -> Void)
}

/// A test build's updater when DEVSITE_UPDATER_LOG names a file: it writes `start` there, so a test reads that the node started it.
public final class RecordingUpdater: NodeUpdater {
    let log: String

    public init(log: String) {
        self.log = log
    }

    public func start(restart _: () -> Void) {
        FileManager.default.createFile(atPath: log, contents: Data("start\n".utf8))
    }
}
