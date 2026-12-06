// `devsite setup`: runs the checks `doctor` runs, plans a step for each red check it can fix, prints the plan, asks once, runs the steps, and checks again (ADR 0007). `bunx devsite init` installs devsite.app and runs it with init's flags.
import Foundation

struct SetupOptions {
    var dryRun = false
    var caRoot: String?
    var tailscaleSecret: String?
    var peerPort: PeerPort?

    static let usage = "usage: devsite setup [--dry-run] [--ca -] [--tailscale-secret -] [--peer-port <machine>=<port>]"

    static func parse(_ args: [String]) -> Result<SetupOptions, StopError> {
        var options = SetupOptions()
        var rest = args[...]
        while let arg = rest.popFirst() {
            let (name, inline) = arg.firstIndex(of: "=").map {
                (String(arg[..<$0]), String(arg[arg.index(after: $0)...]))
            } ?? (arg, nil)
            if name == "--dry-run", inline == nil {
                options.dryRun = true
                continue
            }
            guard ["--ca", "--tailscale-secret", "--peer-port"].contains(name),
                  let value = inline ?? rest.popFirst() else { return .failure(StopError(usage)) }
            if let error = options.take(name, value) {
                return .failure(error)
            }
        }
        if options.caRoot != nil, options.tailscaleSecret != nil {
            return .failure(
                StopError("--ca - and --tailscale-secret - both read standard input: run init once for each"),
            )
        }
        return .success(options)
    }

    /// Sets the flag's value; why the value is refused, or nil.
    private mutating func take(_ name: String, _ value: String) -> StopError? {
        switch name {
        case "--ca":
            guard value == "-"
            else { return StopError("--ca takes only -, which reads the CA root from standard input") }
            caRoot = value
        case "--tailscale-secret":
            guard value == "-" else {
                return StopError("""
                --tailscale-secret takes only -, which reads the secret from standard input, \
                so it stays out of your shell history
                """)
            }
            tailscaleSecret = value
        default:
            switch PeerPort.parse(value) {
            case let .success(peer): peerPort = peer
            case let .failure(error): return error
            }
        }
        return nil
    }

    /// The flag that read stdin, so the questions go to the terminal.
    var pipedFlag: String? {
        caRoot != nil ? "--ca" : tailscaleSecret != nil ? "--tailscale-secret" : nil
    }
}

/// Prints to the process's stdout and stderr; 1 when the setup stopped or a step failed.
public func setupCommand(args: [String], env: [String: String], cwd: String) async -> Int32 {
    let context = Context(env: env, cwd: cwd)
    switch SetupOptions.parse(args) {
    case let .success(options):
        return await context.setup(options)
    case let .failure(error):
        context.writeError("\(error.message)\n")
        return 1
    }
}

extension Context {
    /// As root, every file the setup writes would be root-owned; the setup calls sudo itself for the steps that need it.
    private func refuseRoot() -> Bool {
        refuseRoot("setup", sudoNote: "it calls sudo itself for the steps that need it", rerun: "bunx devsite init")
    }

    /// The checks `doctor` runs, without this repo's. before: the install read before the plan. readAgain: read the install again, as after the run, which can install and start Caddy; an install that then reads as unknown keeps the one read before.
    private func readChecks(_ settings: Settings, before: PlannedCaddy?, readAgain: Bool) async -> ChecksRead {
        let node = await readNode()
        var checks = nodeChecks(node)
        var caddy = readAgain ? nil : before.map { ($0.install, $0.storage) }
        if caddy == nil {
            switch findCaddy(settings) {
            case let .unknown(why):
                if readAgain, let before {
                    caddy = await (before.install, findStorage(before.install))
                } else {
                    checks.append(.red("devsite knows this machine's Caddy install", why, fix: unknownFix()))
                }
            case let .known(install):
                caddy = await (install, findStorage(install))
            }
        }
        if let (install, storage) = caddy {
            await checks += caddyChecks(
                install, storage, cert: certTarget(node), runManual: settings.caddyRunManual,
                loadFix: setupPrintsJson(install, settings) ? jsonFixInSetup : nil,
            )
        }
        var peers: [PeerStatus] = []
        var runtime: String?
        if case let .answered(status) = node {
            peers = await readPeers()
            runtime = status.runtime
        }
        let dns = probeDnsmasq(settings, peers)
        checks += tailscaleChecks(dns.tailscale, peers) + dns.checks
        return ChecksRead(checks: checks, runtime: runtime, dnsmasq: dns.dnsmasq)
    }

    func setup(_ options: SetupOptions) async -> Int32 {
        if refuseRoot() {
            return 1
        }
        let temps = TempFiles(dir: tempDir)
        defer { temps.removeAll() }
        do {
            return try await runSetup(options, temps) ? 0 : 1
        } catch {
            writeError("\((error as? StopError)?.message ?? String(describing: error))\n")
            return 1
        }
    }

    /// Read before the header, so a Caddyfile the setup cannot edit stops it before it prints anything.
    private func findCaddyToPlan(_ settings: Settings) async throws -> PlannedCaddy? {
        guard case let .known(install) = findCaddy(settings) else { return nil }
        let storage = await findStorage(install)
        return try await PlannedCaddy(install: install, storage: storage, plan: planCaddy(install, storage, settings))
    }

    /// True when every step ran and no check waits on a step handed to the user; a stop throws its message.
    private func runSetup(_ options: SetupOptions, _ temps: TempFiles) async throws -> Bool {
        let piped = try readPiped(options)
        let peer = try await peerToSaveLater(options)
        removeDeadRunsTempFiles()
        let settings = try readSettings(self).get()
        let caddy = try await findCaddyToPlan(settings)
        let caImport = try planImport(piped.caRoot, caddy, settings)
        let terminal = askTerminal(stdinPiped: options.pipedFlag != nil)
        defer {
            if let terminal, terminal != STDIN_FILENO {
                close(terminal)
            }
        }
        write("\(paint(.bold, "devsite setup"))\n")
        let read = await readChecks(settings, before: caddy, readAgain: false)
        printSection("Checks", read.checks)
        let input = PlanInput(
            read: read, caddy: caddy, settings: settings, piped: piped, caImport: caImport, terminal: terminal,
        )
        let plan = await planSteps(input, temps)
        let changes = (caddy?.plan.changes ?? []) + plan.dnsmasqChanges
        // Printed until Caddy has the route, so a set-up machine prints nothing.
        let routeMissing = read.checks.contains { $0.isRed && $0.repair == .load }
        let jsonHelp = try caddy.map { $0.plan.printsJson && (!$0.plan.changes.isEmpty || routeMissing) } == true
            ? adaptedJson() : ""
        if options.dryRun {
            try printDryRun(plan.steps, caddy, changes, temps)
            write(jsonHelp)
            return true
        }
        guard try printAndAsk(plan.steps, changes, input, pipedFlag: options.pipedFlag, temps) else {
            write(jsonHelp)
            try await saveAndReport(peer)
            return true
        }
        let rootSucceeded = try await runPlan(plan, pipedSecret: piped.secret)
        try await saveAndReport(peer)
        let afterRun = stepsAfterRun(plan)
        // A trust macOS refused waits for the screen; the phone steps come with the run where it succeeds.
        let phoneSteps = afterRun.contains { $0.repair == .trust && $0.isRoot } || caImport?.replaces != nil
        let waitsOnUser = await printChecksAfter(
            afterRun, settings, before: caddy, phoneSteps: phoneSteps ? caddy?.install : nil,
        )
        write(jsonHelp)
        return rootSucceeded && !waitsOnUser
    }

    /// Prints the plan and asks once; false when the run stops here with nothing to do: no step, or only manual steps and no terminal to ask on. A plan of handed and manual steps changes nothing until a step asks its own question, so it needs no y.
    private func printAndAsk(
        _ steps: [Step], _ changes: [FileChange], _ input: PlanInput, pipedFlag: String?, _ temps: TempFiles,
    ) throws -> Bool {
        guard !steps.isEmpty else {
            write("\n\(paint(.green, "Nothing to do: the setup changed nothing."))\n")
            return false
        }
        printSteps("Plan", steps)
        try printChanges(input.caddy?.install.caddyDir, changes, temps)
        if steps.contains(where: { $0.handedLine == nil && !$0.isManual }) {
            try askToApply(input.terminal, pipedFlag: pipedFlag)
        } else if input.terminal == nil, steps.contains(where: \.isManual) {
            write("\nRun `bunx devsite init` in a terminal to be guided through it.\n")
            return false
        }
        return true
    }

    /// The node takes the route only once dnsmasq answers, so the secret prompt and the report on a piped secret wait for dnsmasq. False when a root step failed.
    private func runPlan(_ plan: SetupPlan, pipedSecret: String?) async throws -> Bool {
        do {
            return try await runSteps(plan.steps) {
                if let ip = plan.dnsmasqIp {
                    await waitForDnsmasq(ip)
                }
                if pipedSecret != nil {
                    await reportRoute()
                }
            }
        } catch let failure as StepFailure {
            throw StopError("\ndevsite setup failed: \(failure.message)")
        }
    }

    private func relativeNote(_ caddyDir: String?, _ changes: [FileChange]) -> String {
        guard let caddyDir, changes.contains(where: { $0.rel != $0.abs }) else { return "" }
        return " (relative paths are in \(caddyDir))"
    }

    /// Each piece ends with its own newline, so the pieces make one multi-file unified diff, whose relative labels patch(1) applies with -p0 from the Caddyfile's directory.
    private func printDiff(_ caddyDir: String?, _ changes: [FileChange], _ temps: TempFiles) throws {
        let diff = try changes.map { try unifiedDiff($0, temps) }.joined()
        write("\n\(paint(.bold, "The diff\(relativeNote(caddyDir, changes))"))\n\n\(paintDiff(diff))\n")
    }

    /// changes: Caddy's files and devsite's dnsmasq files.
    private func printDryRun(_ steps: [Step], _ caddy: PlannedCaddy?, _ changes: [FileChange],
                             _ temps: TempFiles) throws
    {
        if steps.isEmpty {
            write("\n--dry-run: nothing to do.\n")
        } else {
            printSteps("Plan", steps)
        }
        guard changes.isEmpty else {
            write("\n--dry-run: would change \(plural(changes.count, "file", "files")).\n")
            try printDiff(caddy?.install.caddyDir, changes, temps)
            return
        }
        guard let caddy else { return }
        if let caddyfile = caddy.plan.caddyfile {
            write("\n--dry-run: \(caddyfile) and devsite.d are already up to date; nothing to write.\n")
        } else {
            let file = caddy.plan.userFile.map { "\($0) is already up to date" } ?? "no file"
            write("\n--dry-run: \(file); nothing to write.\n")
        }
    }

    /// A file devsite writes whole holds nothing of the user's, so the plan names it in one line; --dry-run prints its diff.
    private func printChanges(_ caddyDir: String?, _ changes: [FileChange], _ temps: TempFiles) throws {
        let shown = changes.filter { $0.generated == nil }
        if !shown.isEmpty {
            try printDiff(caddyDir, shown, temps)
        }
        let named = changes.compactMap { change in
            change.generated.map { "  \(change.rel) — \($0), \(exists(change.abs) ? "rewritten" : "new")\n" }
        }
        if !named.isEmpty {
            write("\n\(named.joined())")
        }
    }

    /// The port of --peer-port, which the node saves at once when it answers; the port still to save once the steps start the node, or nil.
    private func peerToSaveLater(_ options: SetupOptions) async throws -> PeerPort? {
        guard let peer = options.peerPort else { return nil }
        let nodeRuns = await readNode().isAnswered
        if options.dryRun {
            if nodeRuns, let why = await savePeerPort(peer, check: true) {
                throw StopError(why)
            }
            write("--dry-run: would save port \(peer.port) for \(peer.machine).\n")
            return nil
        }
        guard nodeRuns else { return peer }
        try await saveAndReport(peer)
        return nil
    }

    private func saveAndReport(_ peer: PeerPort?) async throws {
        guard let peer else { return }
        if let why = await savePeerPort(peer, check: false) {
            throw StopError("\(why); nothing changed.")
        }
        write("Saved port \(peer.port) for \(peer.machine): this machine's node calls it there.\n")
    }

    private func askToApply(_ terminal: Int32?, pipedFlag: String?) throws {
        guard let terminal else {
            throw StopError(pipedFlag.map { flag in
                """
                no terminal to ask on — cannot ask for confirmation; nothing changed. \
                Run `init \(flag) -` in a terminal, or add --dry-run to inspect the plan.
                """
            } ?? """
            stdin is not a TTY — cannot ask for confirmation; nothing changed. \
            Run interactively, or use --dry-run to inspect the plan.
            """)
        }
        guard confirm("\n\(paint(.bold, "Apply these changes?"))", defaultYes: true, terminal: terminal) else {
            throw StopError("Stopped — nothing changed.")
        }
    }

    /// A check the run just tried to fix points at that step: its fix line would send the user back to this same run; a manual step the user skipped keeps its check's fix. A check that waits on a step handed to the user reports that step: a green one reads the config Caddy had before the run. True when a red check waits on the user, so a script that runs the setup sees the failure. phoneSteps: the Caddy install whose CA root the per-phone steps name, nil for no phone steps.
    private func printChecksAfter(
        _ steps: [Step], _ settings: Settings, before: PlannedCaddy?, phoneSteps: KnownInstall?,
    ) async -> Bool {
        let after = await readChecks(settings, before: before, readAgain: true).checks
        let ran = Dictionary(steps.compactMap { step in
            step.handedLine == nil && !step.isManual ? step.repair.map { ($0, step.text) } : nil
        }) { first, _ in first }
        let handedStep = Dictionary(steps.enumerated().compactMap { index, step in
            step.handedLine == nil ? nil : step.repair.map { ($0, index + 1) }
        }) { first, _ in first }
        let checksAfter = after.map { check -> Check in
            guard let repair = check.repair else { return check }
            var changed = check
            if let step = handedStep[repair] {
                if check.isRed {
                    changed.state = .red(fix: "do step \(step) below")
                } else {
                    changed.state = .skipped
                    changed.detail = "waits on step \(step) below"
                }
            } else if check.isRed, let text = ran[repair] {
                changed.state = .red(fix: "read the output of the step \"\(text)\" above: it ran and this is still red")
            }
            return changed
        }
        printSection("Checks after this run", checksAfter)
        printNextSteps(steps)
        if let install = phoneSteps {
            await printPhoneSteps(findStorage(install))
        }
        if handedStep.isEmpty, !checksAfter.contains(where: \.isRed) {
            write("\nFrom now on, run `bun dev` in any project; it needs no sudo.\n")
        }
        return checksAfter.contains { $0.isRed && $0.repair.map { handedStep[$0] != nil } == true }
    }
}
