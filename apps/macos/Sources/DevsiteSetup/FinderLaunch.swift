// A launch of devsite.app from Finder (ADR 0007): the app's launcher runs `devsite opened-from-finder`, which runs the setup's checks. With every check green it only registers the devsite node; with a red check it opens a Terminal window that runs the app's `devsite setup`, so the plan, the diff, and the prompts have one front end, and the steps that need this machine's screen (the trust) run there.
import DevsiteMachine
import DevsiteSteps

/// The script in the app's Resources that Terminal runs (build.sh copies it there).
let setupScriptName = "devsite setup.command"

/// Exits with `open`'s status.
package func openedFromFinderCommand(env: [String: String], cwd: String) async -> Int32 {
    await Context(env: env, cwd: cwd).openedFromFinder()
}

extension Context {
    /// A settings file the setup cannot read is red too: the setup in Terminal prints why.
    func openedFromFinder() async -> Int32 {
        let red = switch readSettings() {
        case let .success(settings):
            await readChecks(settings, before: nil, readAgain: false).checks.contains(where: \.isRed)
        case .failure:
            true
        }
        // -n: the launcher that runs this command is still open, and `open` would only bring it to the front.
        return red ? openSetupInTerminal() : exec(
            "open",
            ["-n", "-a", appPath, "--args", "register"],
            seconds: TimeLimit.slow,
        ).status
    }

    func openSetupInTerminal() -> Int32 {
        exec("open", ["-a", "Terminal", "\(launchedApp)/Contents/Resources/\(setupScriptName)"],
             seconds: TimeLimit.slow).status
    }

    /// The copy that was double-clicked: a copy outside /Applications still opens its own setup, which tells the user to install the app.
    private var launchedApp: String {
        let program = "/Contents/MacOS/devsite"
        guard let path = env.devsite.program, path.hasSuffix(program) else { return appPath }
        return String(path.dropLast(program.count))
    }
}
