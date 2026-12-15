// `devsite uninstall`: removes what the setup wrote on this machine (ADR 0007), then asks before it changes the Caddy config or a thing the user or other machines also use. `bunx devsite uninstall` runs it.
import DevsiteMachine
import DevsiteSteps
import Foundation

/// Prints to the process's stdout and stderr; 1 when it stopped, a change failed, or it could not read the Caddy config.
package func uninstallCommand(env: [String: String], cwd: String) async -> Int32 {
    await Context(env: env, cwd: cwd).uninstall()
}

/// The steps that remove devsite's part of the Caddy config, and the diff of the config file they change. firstBackup: Caddyfile.pre-devsite, when the setup saved one.
struct CaddyRemoval {
    let steps: [Step]
    let changes: [FileChange]
    let firstBackup: String?
}

/// nothing: the Caddy config holds nothing of devsite's. unreadable: why uninstall cannot read it.
enum CaddyRemovalPlan {
    case nothing
    case unreadable(String)
    case plan(CaddyRemoval)
}

/// One root step of uninstall. files: what it removes, which the plan names.
struct RootRemoval {
    let text: String
    var files: [String]
    var commands: [RootCommand]
}

/// One question about a thing the user or other machines also use. The question carries no [Y/n]: the prompt adds it from defaultYes.
struct SharedItem {
    let heading: String
    let details: [String]
    let question: String
    let defaultYes: Bool
    let done: String
    let kept: String
    let run: () async throws -> Void
}

/// What uninstall asks about after devsite's own files, and what it only says. Read before devsite's own files go: the node answers for the other machines only while it runs, and the settings and the secret go with devsite's files. route: asked once the user says yes to the plan and before its steps run, because the steps delete the secret the route's deletion needs.
struct SharedPlan {
    var route: SharedItem?
    var items: [SharedItem] = []
    var notes: [String] = []
    var showOauthClientLink = false
}

extension Context {
    /// A failed sudo call leaves root files in place, so uninstall stops before it reports them removed.
    func runOrStop(_ steps: [Step]) async throws {
        guard try await runSteps(steps, afterRoot: {}) else {
            throw StepFailure("\ndevsite uninstall stopped: the sudo call failed. Run `bunx devsite uninstall` again.")
        }
    }

    /// A step's failure prints its own message; any other error prints as Swift describes it.
    func writeFailure(_ error: Error) {
        writeError("\((error as? StepFailure)?.message ?? String(describing: error))\n")
    }
}

extension Context {
    func uninstall() async -> Int32 {
        if refuseRoot("uninstall", sudoNote: "it calls sudo itself for the steps that need it",
                      rerun: "bunx devsite uninstall")
        {
            return 1
        }
        let temps = TempFiles(dir: tempDir)
        defer { temps.removeAll() }
        do {
            return try await runUninstall(temps)
        } catch {
            writeFailure(error)
            return 1
        }
    }

    private func runUninstall(_ temps: TempFiles) async throws -> Int32 {
        write("\(paint(.bold, "devsite uninstall"))\n")
        let steps = ownSteps()
        let caddy = await planCaddyRemoval(temps)
        let terminal = askTerminal(stdinPiped: false)
        if steps.isEmpty, case .nothing = caddy {
            return await uninstallWithNothingLeft(temps, terminal)
        }
        guard let terminal else {
            try printPlanWithNoTerminal(steps, caddy, temps)
            return 1
        }
        let shared = await planShared(temps)
        var routeOk = true
        if !steps.isEmpty {
            guard let asked = try await removeOwnFiles(steps, shared, terminal) else { return 1 }
            routeOk = asked
        }
        let caddyOk = try await removeCaddyPart(caddy, temps, terminal)
        let asked = await askShared(shared, terminal)
        return asked && routeOk && caddyOk ? 0 : 1
    }

    /// A machine with nothing of devsite's left still gets the questions about what devsite may have installed, so a second run can remove them.
    private func uninstallWithNothingLeft(_ temps: TempFiles, _ terminal: Int32?) async -> Int32 {
        let nothing = "\n\(paint(.green, "Nothing to remove: devsite has no files on this machine."))\n"
        guard let terminal else {
            write(nothing)
            return 0
        }
        let shared = await planShared(temps)
        guard !shared.items.isEmpty || !shared.notes.isEmpty else {
            write(nothing)
            return 0
        }
        write("\n\(paint(.green, "devsite has no files on this machine."))\n")
        return await askShared(shared, terminal) ? 0 : 1
    }

    private func printPlanWithNoTerminal(_ steps: [Step], _ caddy: CaddyRemovalPlan, _ temps: TempFiles) throws {
        if !steps.isEmpty {
            printSteps("Plan", steps)
        }
        if case let .plan(removal) = caddy {
            try printCaddyRemoval(removal, temps)
        }
        writeError("""
        stdin is not a TTY — cannot ask for confirmation; nothing changed. \
        Run `bunx devsite uninstall` in a terminal.\n
        """)
    }

    /// nil when the user answered n; else whether the route question's change, when asked, succeeded.
    private func removeOwnFiles(_ steps: [Step], _ shared: SharedPlan, _ terminal: Int32) async throws -> Bool? {
        printSteps("Plan", steps)
        guard confirm("\n\(paint(.bold, "Remove devsite from this machine?"))", defaultYes: true, terminal: terminal)
        else {
            writeError("Stopped — nothing changed.\n")
            return nil
        }
        let routeOk = if let route = shared.route {
            await askItem(route, terminal)
        } else {
            true
        }
        try await runOrStop(steps)
        printNextSteps(steps)
        write("\n\(paint(.green, "devsite's own files are removed from this machine."))\n")
        return routeOk
    }

    /// False when uninstall could not read the Caddy config.
    private func removeCaddyPart(_ caddy: CaddyRemovalPlan, _ temps: TempFiles,
                                 _ terminal: Int32) async throws -> Bool
    {
        switch caddy {
        case .nothing:
            return true
        case let .unreadable(why):
            writeError("\n\(why)\nuninstall leaves your Caddy config as it is.\n")
            return false
        case let .plan(removal):
            try await removeCaddyConfig(removal, temps, terminal)
            return true
        }
    }

    // MARK: - devsite's own files

    /// What the setup wrote that is devsite's alone; one y removes all of it.
    private func ownSteps() -> [Step] {
        var steps: [Step] = []
        if exists(appPath) || exists(launchAgentPlist) {
            steps.append(Step(
                text: "stop the devsite node, unregister it, and remove devsite.app",
                details: [appPath, launchAgentPlist].filter(exists), fixes: [],
                action: .run { [self] in
                    try await stopNode(rerun: "`bunx devsite uninstall`")
                    try? FileManager.default.removeItem(atPath: appPath)
                },
            ))
        }
        let homeDirs = [supportDir, (nodeLog as NSString).deletingLastPathComponent].filter(exists)
        if !homeDirs.isEmpty {
            steps.append(Step(
                text: "remove devsite's files in your home folder: its state, settings and log",
                details: homeDirs, fixes: [],
                action: .run {
                    for dir in homeDirs {
                        try? FileManager.default.removeItem(atPath: dir)
                    }
                },
            ))
        }
        steps += rootFileSteps()
        if case .missing = secretState() {} else {
            steps.append(Step(
                text: "delete the Tailscale OAuth client secret from the login Keychain",
                details: [secretItem], fixes: [],
                action: .afterRoot { [self] in
                    guard exec("security", ["delete-generic-password"] + secretArgs, seconds: TimeLimit.prompt)
                        .status == 0
                    else {
                        throw StepFailure("`security` could not delete the secret from the login Keychain")
                    }
                },
            ))
        }
        return sortSteps(steps)
    }

    /// devsite's root LaunchDaemons and files, removed in the one sudo call. The directory both daemons' files share goes in the last step, whichever that is.
    private func rootFileSteps() -> [Step] {
        var removals = [removeCaddyFirewall(), removeDnsmasq(), removeFirewallEntries()].compactMap(\.self)
        let dir = rootFilesDir(env)
        if exists(dir) {
            var last = removals.popLast() ?? RootRemoval(text: "remove devsite's root files", files: [], commands: [])
            last.files.append(dir)
            last.commands.append(RootCommand(["rm", "-rf", dir]))
            removals.append(last)
        }
        return removals.map { removal in
            Step(text: removal.text, details: removal.files, fixes: [], action: .root(removal.commands))
        }
    }
}
