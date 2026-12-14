// The updater the node runs (ADR 0008): Sparkle in a published build (Sources/DevsiteUpdater), a stand-in in a test build.
import Foundation

/// Sparkle needs the main thread, where the node's run loop runs.
@preconcurrency @MainActor
public protocol NodeUpdater: Sendable {
    /// Starts the checks of the feed, about once a day. `installing` runs before an update replaces the app; `restart` ends the node once it is installed, so the new node starts.
    func start(installing: @escaping () -> Void, restart: @escaping () -> Void)
    /// Checks the feed now, as when a project registers with a newer devsite.
    func checkNow()
}

/// A test build's updater when DEVSITE_UPDATER_LOG names a file: it writes `start` there, then `check` for each check, so a test reads what the node asked of it.
public final class RecordingUpdater: NodeUpdater {
    let log: String

    public init(log: String) {
        self.log = log
    }

    public func start(installing _: () -> Void, restart _: () -> Void) {
        FileManager.default.createFile(atPath: log, contents: Data("start\n".utf8))
    }

    public func checkNow() {
        appendText("check\n", to: log)
    }
}

/// Written before the updater installs, so the node's start after the update runs the checks (ADR 0008); `devsite after-update` deletes it.
public func updateMarkerFile(_ env: [String: String]) -> String {
    "\(supportDir(env))/update-installed"
}

/// The marker stays when the start after the update fails, so the node's next start runs the checks again.
public func hasUpdateMarker(_ env: [String: String]) -> Bool {
    FileManager.default.fileExists(atPath: updateMarkerFile(env))
}

/// A marker it cannot write is logged; the start after the update then runs no checks.
public func writeUpdateMarker(_ env: [String: String]) {
    let file = updateMarkerFile(env)
    do {
        try FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
        )
        try Data().write(to: URL(fileURLWithPath: file))
    } catch {
        logError("could not write \(file): \(error)")
    }
}

/// Release versions as semantic-release writes them: major.minor.patch.
public func isOlder(_ first: String, _ second: String) -> Bool {
    func parts(_ version: String) -> [Int] {
        version.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "-" }.prefix(3)
            .map { Int($0.prefix { $0.isNumber }) ?? 0 }
    }
    let (x, y) = (parts(first), parts(second))
    for i in 0 ..< 3 {
        let diff = (i < x.count ? x[i] : 0) - (i < y.count ? y[i] : 0)
        if diff != 0 {
            return diff < 0
        }
    }
    return false
}
