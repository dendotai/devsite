// The file the node writes before its updater installs, so the node's start after the update runs the checks (ADR 0008); `devsite after-update` deletes it.
import Foundation

package func updateMarkerFile(_ env: [String: String]) -> String {
    "\(supportDir(env))/update-installed"
}

/// The marker stays when the start after the update fails, so the node's next start runs the checks again.
package func hasUpdateMarker(_ env: [String: String]) -> Bool {
    exists(updateMarkerFile(env))
}

/// A marker it cannot write is logged; the start after the update then runs no checks.
package func writeUpdateMarker(_ env: [String: String]) {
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
