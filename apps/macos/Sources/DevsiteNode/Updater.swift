// The updater the node runs (ADR 0008): Sparkle in a published build (Sources/DevsiteUpdater), a stand-in in a test build.
import Foundation

/// Sparkle needs the main thread, where the node's run loop runs.
@preconcurrency @MainActor
public protocol NodeUpdater {
    /// Starts the checks of the feed, about once a day. `restart` ends the node once an update is installed, so the new node starts.
    func start(restart: @escaping () -> Void)
}

/// A test build's updater when DEVSITE_UPDATER_LOG names a file: it appends one line per call, so a test reads what the node asked of it.
public final class RecordingUpdater: NodeUpdater {
    let log: String

    public init(log: String) {
        self.log = log
    }

    public func start(restart _: () -> Void) {
        record("start")
    }

    private func record(_ line: String) {
        guard let file = FileHandle(forWritingAtPath: log) ?? {
            FileManager.default.createFile(atPath: log, contents: nil)
            return FileHandle(forWritingAtPath: log)
        }() else { return }
        file.seekToEndOfFile()
        file.write(Data("\(line)\n".utf8))
        try? file.close()
    }
}
