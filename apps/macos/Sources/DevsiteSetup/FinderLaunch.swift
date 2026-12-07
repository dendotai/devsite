// A launch of devsite.app from Finder (ADR 0007): the app's launcher runs `devsite opened-from-finder`, which runs the setup's checks. With every check green it only registers the devsite node; with a red check it opens a Terminal window that runs the app's `devsite setup`, so the plan, the diff, and the prompts have one front end, and the steps that need this machine's screen (the trust) run there.

/// The script in the app's Resources that Terminal runs (build.sh copies it there).
let setupScriptName = "devsite setup.command"

/// Exits with `open`'s status.
public func openedFromFinderCommand(env: [String: String], cwd: String) async -> Int32 {
    await Context(env: env, cwd: cwd).openedFromFinder()
}

extension Context {
    /// A settings file the setup cannot read is red too: the setup in Terminal prints why.
    func openedFromFinder() async -> Int32 {
        let red = switch readSettings(self) {
        case let .success(settings):
            await readChecks(settings, before: nil, readAgain: false).checks.contains(where: \.isRed)
        case .failure:
            true
        }
        // -n: the launcher that runs this command is still open, and `open` would only bring it to the front.
        let args = red
            ? ["-a", "Terminal", "\(appPath)/Contents/Resources/\(setupScriptName)"]
            : ["-n", "-a", appPath, "--args", "register"]
        return exec("open", args).status
    }
}
