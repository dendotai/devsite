// The setup's Caddy steps: the files it writes (the user's Caddyfile or JSON config, and devsite.d), each shown as a diff first, with one backup of the user's file per write; the admin API requests for a Caddy with no config file; and the install, start, and load of Caddy. A root Caddy's writes, start, and load join the one sudo call (ADR 0002); the caddy.run setting hands the start and the load to the user (ADR 0004).
import Foundation

/// One planned file write. rel: the diff's label, the path relative to the Caddyfile's directory. generated: what a file devsite writes whole is; the plan names such a file in one line, and --dry-run prints its diff.
struct FileChange {
    let rel: String
    let abs: String
    let next: String
    let generated: String?
}

/// The files the setup writes to show a diff or to copy into place under sudo, as `devsite.next.<pid>.<n>` in the temp directory, so a later run deletes them when this one no longer runs.
final class TempFiles {
    private let dir: String
    private var paths: [String] = []

    init(dir: String) {
        self.dir = dir
    }

    /// One count for every instance in the process, so two sets of temp files never take one name.
    private nonisolated(unsafe) static var written = 0
    private static let lock = NSLock()

    func write(_ text: String) -> String {
        let number = Self.lock.withLock {
            defer { Self.written += 1 }
            return Self.written
        }
        let path = (dir as NSString).appendingPathComponent("devsite.next.\(getpid()).\(number)")
        paths.append(path)
        FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
        return path
    }

    func removeAll() {
        for path in paths {
            try? FileManager.default.removeItem(atPath: path)
        }
        paths = []
    }
}

private let adminWaitSeconds = 5.0

func backups(_ userFile: String) -> (first: String, last: String) {
    ("\(userFile).pre-devsite", "\(userFile).bak")
}

extension Context {
    var tempDir: String {
        // TMPDIR, as `init`'s Node read it for the directory it wrote its temp files to.
        env["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? NSTemporaryDirectory()
    }

    /// DEVSITE_CADDY_WAIT_MS shortens the wait for Caddy's admin API in tests.
    var adminWait: Double {
        env["DEVSITE_CADDY_WAIT_MS"].flatMap(Double.init).map { $0 / 1000 } ?? adminWaitSeconds
    }

    /// Starting the service returns before the new Caddy listens, and the checks after the run need its admin API. Any HTTP answer means the listener is up.
    func waitForCaddyAdmin() async -> Bool {
        let deadline = Date().addingTimeInterval(adminWait)
        while true {
            if await httpGet("\(adminBase)/config/", headers: ["Origin": adminBase], seconds: 0.5) != nil {
                return true
            }
            if Date() >= deadline {
                return false
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - The diff

    /// diff's contract: exit 0 identical, exit 1 different; any other exit must never read as a change and lead to a write over a diff nobody saw. By its full path, as tests put only stand-ins on PATH.
    func unifiedDiff(_ change: FileChange, _ temps: TempFiles) throws -> String {
        let current = exists(change.abs) ? change.abs : "/dev/null"
        let label = current == "/dev/null" ? "/dev/null" : change.rel
        let diff = exec("/usr/bin/diff", ["-u", "-L", label, "-L", change.rel, current, temps.write(change.next)])
        guard !diff.missing,
              diff.status <= 1 else { throw StopError("could not diff \(change.rel): diff exited \(diff.status)") }
        return diff.raw
    }

    func paintDiff(_ diff: String) -> String {
        diff.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            if line.hasPrefix("+++ ") || line.hasPrefix("--- ") {
                return paint(.bold, String(line))
            }
            if line.hasPrefix("@@") {
                return paint(.cyan, String(line))
            }
            if line.hasPrefix("+") {
                return paint(.green, String(line))
            }
            return line.hasPrefix("-") ? paint(.red, String(line)) : String(line)
        }.joined(separator: "\n")
    }

    // MARK: - The writes

    /// The one backup this write makes: none for an empty file, which the diff shows as new. A file that already holds devsite's lines is past its first write, even when an empty first one left no .pre-devsite.
    private func backup(_ plan: CaddyPlan) -> (from: String, to: String)? {
        guard let userFile = plan.userFile, plan.changes.contains(where: { $0.abs == userFile }) else { return nil }
        let text = readText(userFile) ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let (first, last) = backups(userFile)
        let touched = exists(first) || hasImportLine(text) || text.contains("\"@id\": \"devsite.")
        return (userFile, touched ? last : first)
    }

    private func dirsToMake(_ plan: CaddyPlan) -> [String] {
        Set(plan.changes.filter { $0.abs != plan.userFile }.map { ($0.abs as NSString).deletingLastPathComponent })
            .sorted()
    }

    private func applyChanges(_ plan: CaddyPlan) throws(StepFailure) {
        do {
            if let backup = backup(plan) {
                try Data(contentsOf: URL(fileURLWithPath: backup.from)).write(to: URL(fileURLWithPath: backup.to))
            }
            for dir in dirsToMake(plan) {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
            for change in plan.changes {
                try Data(change.next.utf8).write(to: URL(fileURLWithPath: change.abs))
            }
        } catch {
            throw StepFailure("could not write devsite's Caddy files: \(error.localizedDescription)")
        }
    }

    /// Under a root Caddy its files are root-owned: each file is staged in the temp directory and copied into place with sudo.
    private func rootWriteCommands(_ plan: CaddyPlan, _ temps: TempFiles) -> [RootCommand] {
        var commands: [[String]] = []
        if let backup = backup(plan) {
            commands.append(["cp", backup.from, backup.to])
        }
        commands += dirsToMake(plan).map { ["mkdir", "-p", $0] }
        commands += plan.changes.map { ["cp", temps.write($0.next), $0.abs] }
        return commands.map { RootCommand($0) }
    }

    /// Inside the one sudo call the setup cannot wait in its own process, so the shell waits for the admin API as waitForCaddyAdmin does: any HTTP answer means the listener is up.
    private func waitForAdminCommand() -> RootCommand {
        let seconds = formatSeconds(adminWait)
        let stop = """
        the Caddy service did not start within \(seconds) s. If you run Caddy another way, set caddy.run to \
        "manual" in \(settingsFile), start Caddy that way, then run `bunx devsite init` again.
        """
        let tries = Int((adminWait * 10).rounded())
        let script = """
        i=0; until curl -so /dev/null \(adminBase)/config/; do i=$((i+1)); \
        [ $i -ge \(tries) ] && { echo \(shellQuote(stop)) >&2; exit 1; }; sleep 0.1; done
        """
        return RootCommand(["sh", "-c", script], shown: "wait up to \(seconds) s for Caddy's admin API")
    }

    func reloadCommand(_ install: KnownInstall, _ userFile: String) -> [String] {
        let adapter = install.config.caddyfilePath == nil ? [] : ["--adapter", "caddyfile"]
        return ["caddy", "reload", "--config", userFile] + adapter
    }

    /// A start reads the files written before it, so a run that starts Caddy needs no load.
    func loadsConfig(_ plan: CaddyPlan, _ repairs: Set<Repair>) -> Bool {
        plan.userFile != nil && !repairs.contains(.start) && (!plan.changes.isEmpty || repairs.contains(.load))
    }

    func sendOps(_ requests: [AdminOp]) async throws(StepFailure) {
        for request in requests {
            let deletes = request.method == "DELETE"
            let answer = await httpSend(
                "\(adminBase)\(request.path)", method: request.method,
                body: deletes ? nil : Data(request.body.stringify(indent: nil).utf8),
                headers: deletes ? ["Origin": adminBase] : ["Origin": adminBase, "content-type": "application/json"],
                seconds: 10,
            )
            guard let answer, answer.succeeded else {
                let why = answer.map { answer in
                    let body = String(bytes: answer.body, encoding: .utf8) ?? ""
                    return "HTTP \(answer.status): \(body.trimmingCharacters(in: .whitespacesAndNewlines))"
                } ?? "no answer"
                throw StepFailure("Caddy's admin API refused \(request.method) \(request.path) (\(why))")
            }
        }
    }

    private func runOrFail(_ program: String, _ args: [String]) throws(StepFailure) {
        guard runInTerminal(program, args) == 0 else { throw StepFailure("`\(shellLine([program] + args))` failed") }
    }

    // MARK: - The steps

    private func handedDetail(_ action: String) -> String {
        "\(manualNote("caddy.run")), so init does not \(action) it"
    }

    /// The steps before the config reaches Caddy: the install, and the write of devsite's files. The setup's other steps for Caddy (the import of `--ca -`'s root) go between these and the load.
    func caddyWriteSteps(
        _ plan: CaddyPlan, _ install: KnownInstall, _ repairs: Set<Repair>, temps: TempFiles,
    ) -> [Step] {
        var steps: [Step] = []
        if repairs.contains(.install) {
            steps.append(Step(text: "install Caddy with Homebrew", repair: .install, action: .run {
                try runOrFail("brew", ["install", "caddy"])
            }))
        }
        if !plan.changes.isEmpty {
            steps.append(writeStep(plan, install, temps))
        }
        return steps
    }

    /// Allows the running Caddy's resolved path, and drops the entries of Caddy Cellar paths a `brew upgrade` deleted, so the list does not grow with each upgrade.
    func caddyFirewallSteps(_ repairs: Set<Repair>, _ install: KnownInstall?) -> [Step] {
        guard repairs.contains(.unblockCaddy), let binary = install?.running?.binary else { return [] }
        let gone = firewallList().map(\.path).filter { $0.contains("/Cellar/caddy/") && !exists($0) }
        let removes = gone.map { RootCommand([socketfilterfw, "--remove", $0]) }
        let step = Step(
            text: "let other machines reach Caddy through the macOS firewall",
            repair: .unblockCaddy,
            action: .root(removes + firewallAllowCommands(resolvedPath(binary))),
        )
        return [step]
    }

    /// A restart runs the program Homebrew installed in place of the one a `brew upgrade` deleted. devsite restarts only Homebrew's Caddy, and none the caddy.run setting hands to the user.
    func upgradeRestartStep(_ install: KnownInstall, manual: Bool) -> Step {
        let text = "restart Caddy, so it runs the installed program"
        guard case .homebrew = install.kind, !manual else {
            return Step(text: "\(text), yourself", repair: .restartCaddy, action: .handed("restart Caddy"))
        }
        return Step(text: text, repair: .restartCaddy, action: .run {
            try await restartCaddy(failure: """
            Caddy did not answer within \(formatSeconds(adminWait)) s of its restart. See \
            \(install.log ?? "Caddy's log"), then run `bunx devsite init` again.
            """)
        })
    }

    /// The steps that bring the config into Caddy: the start, or the load, and the admin API requests. manual: the caddy.run setting hands the start and the load to the user.
    func caddyLoadSteps(_ plan: CaddyPlan, _ install: KnownInstall, _ repairs: Set<Repair>, manual: Bool) -> [Step] {
        var steps: [Step] = []
        if repairs.contains(.start) {
            steps.append(startStep(install, manual: manual))
        } else if let userFile = plan.userFile, loadsConfig(plan, repairs) {
            steps.append(loadStep(plan, reloadCommand(install, userFile), install, manual: manual))
        }
        if !plan.adminOps.isEmpty {
            steps.append(Step(
                text: "add devsite's route to Caddy through its admin API",
                details: plan.adminOps.map(\.planLine) + (plan.restartNote.map { [$0] } ?? []),
                repair: .load, action: .run { try await sendOps(plan.adminOps) },
            ))
        }
        return steps
    }

    private func writeStep(_ plan: CaddyPlan, _ install: KnownInstall, _ temps: TempFiles) -> Step {
        let dir = install.caddyDir
        var details = plan.guardedSites.map {
            "adds `import devsite-guard` to your site \($0): the guard keeps the LAN out of it in place of default_bind"
        }
        details += plan.removedBinds.map {
            "deletes \(jsonText($0)) from the Caddyfile: "
                + "Caddy cannot run as you with it, and the guard keeps the LAN out"
        }
        if !plan.guardedSites.isEmpty {
            details.append("to keep default_bind instead, answer n and \(keepBindsWithRoot)")
        }
        let action: StepAction = install.user == .root
            ? .root(rootWriteCommands(plan, temps)) : .run { try applyChanges(plan) }
        return Step(
            text: "write \(plural(plan.changes.count, "file", "files")) in \(dir)",
            planNote: ", as the diff below shows", details: details, repair: nil, action: action,
        )
    }

    /// Caddy serves nothing while its admin API is down, so the start drops no live route; the new process reads the files written above.
    private func startStep(_ install: KnownInstall, manual: Bool) -> Step {
        if manual {
            return Step(
                text: "start Caddy yourself, so it reads devsite's files", details: [handedDetail("start")],
                repair: .start, action: .handed("make Caddy's admin API answer on \(adminBase)"),
            )
        }
        if install.user == .root {
            return Step(text: "start Caddy as root", repair: .start, action: .root([
                RootCommand(["brew", "services", "start", "caddy"]), waitForAdminCommand(),
            ]))
        }
        let log = install.log ?? "Caddy's log"
        return Step(text: "start Caddy as you", repair: .start, action: .run {
            try runOrFail("brew", ["services", "start", "caddy"])
            guard await waitForCaddyAdmin() else {
                // `brew services start` does nothing for a service launchd still has loaded after Caddy crashed.
                throw StepFailure("""
                the Caddy service did not start within \(formatSeconds(adminWait)) s. See \(log).
                If `brew services start caddy` said the service is already started, Caddy crashed while loaded: \
                run `brew services restart caddy`, then `bunx devsite init` again.
                If you run Caddy another way, set caddy.run to "manual" in \(settingsFile), start Caddy that way, \
                then run `bunx devsite init` again.
                """)
            }
        })
    }

    /// `caddy reload` adapts a Caddyfile and posts the config to the running Caddy's admin API, whatever service manager runs Caddy.
    private func loadStep(_ plan: CaddyPlan, _ reload: [String], _ install: KnownInstall, manual: Bool) -> Step {
        let text = "load the Caddy config through Caddy's admin API"
        if manual {
            return Step(
                text: "reload Caddy yourself, so it reads the files written above",
                details: [handedDetail("reload")] + plan.dropped, repair: .load, action: .handed(shellLine(reload)),
            )
        }
        if install.user == .root {
            return Step(text: text, details: plan.dropped, repair: .load, action: .root([RootCommand(reload)]))
        }
        return Step(text: text, details: plan.dropped, repair: .load, action: .run {
            try runOrFail("caddy", Array(reload.dropFirst()))
        })
    }
}
