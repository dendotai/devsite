// The devsite node's start after an update (ADR 0008): the node finds the marker it wrote before the install and has the app's launcher run `devsite after-update` in the user's login shell. It runs the checks and opens the setup in Terminal only for a red check whose setup step no earlier start showed, so a check that stays red (the CA trust that waits for the screen) opens no window at each update.
import DevsiteMachine
import DevsiteSteps
import Foundation

extension CheckId {
    static let settingsFile = CheckId("settings-file")
}

/// The red checks whose setup step a start after an update showed, one id per line.
let shownStepsName = "setup-steps-shown"

/// Exits with `open`'s status, or 0 when nothing opens.
package func afterUpdateCommand(env: [String: String], cwd: String) async -> Int32 {
    await Context(env: env, cwd: cwd).afterUpdate()
}

extension Context {
    func afterUpdate() async -> Int32 {
        guard hasUpdateMarker(env) else { return 0 }
        defer { try? FileManager.default.removeItem(atPath: updateMarkerFile(env)) }
        // The setup plans a step only for a red check that has one; a settings file it cannot read is one step too, where the setup says why.
        let steps: [CheckId] = switch readSettings() {
        case let .success(settings):
            await readChecks(settings, before: nil, readAgain: false).checks
                .filter { $0.isRed && $0.hasStep }.map(\.id)
        case .failure:
            [.settingsFile]
        }
        let file = "\(supportDir)/\(shownStepsName)"
        let shown = Set((readText(file) ?? "").split(separator: "\n").map(String.init))
        let new = steps.map(\.text).filter { !shown.contains($0) }
        guard !new.isEmpty else { return 0 }
        let status = openSetupInTerminal()
        // A step counts as shown only once Terminal opened it.
        if status == 0 {
            appendText(new.map { "\($0)\n" }.joined(), to: file)
        }
        return status
    }
}
