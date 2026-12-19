// `devsite setup`: runs the checks of this machine `doctor` runs, plans a step for each red check it can fix, prints the plan, asks once, runs the steps, and checks again (ADR 0007). `bunx devsite init` installs devsite.app and runs it with init's flags.
import DevsiteCaddy
import DevsiteMachine
import DevsiteSteps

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
package func setupCommand(args: [String], env: [String: String], cwd: String) async -> Int32 {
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

    /// True when every step ran and no check waits on a step handed to the user; a stop throws its message.
    private func runSetup(_ options: SetupOptions, _ temps: TempFiles) async throws -> Bool {
        let piped = try readPiped(options)
        let peer = try await peerToSaveLater(options.peerPort, dryRun: options.dryRun)
        removeDeadRunsTempFiles()
        let settings = try readSettings().get()
        let found = await findCaddyAndStorage(settings)
        // Planned before the header, so a Caddyfile the setup cannot edit stops it before it prints anything.
        let caddy = try await planCaddy(found, settings, importing: piped.caRoot)
        let terminal = askTerminal(stdinPiped: options.pipedFlag != nil)
        defer { closeAskTerminal(terminal) }
        write("\(paint(.bold, "devsite setup"))\n")
        let read = await readMachine(settings, found, for: .setup)
        printSection("Checks", read.checks)
        let input = PlanInput(read: read, caddy: caddy, piped: piped, terminal: terminal)
        let plan = await planThings(input, temps)
        let jsonHelp = try caddy.map { try jsonToAdd($0, read.checks) } ?? ""
        if options.dryRun {
            try printDryRun(plan, input, temps)
            write(jsonHelp)
            return true
        }
        guard try printAndAsk(plan, input, pipedFlag: options.pipedFlag, temps) else {
            write(jsonHelp)
            try await saveAndReport(peer)
            return true
        }
        let rootSucceeded = try await runPlan(plan)
        try await saveAndReport(peer)
        let afterRun = plan.caddy.map { stepsAfterRun(plan.steps, $0) } ?? plan.steps
        let waitsOnUser = await printChecksAfter(afterRun, settings, before: caddy)
        write(jsonHelp)
        return rootSucceeded && !waitsOnUser
    }

    /// Prints the plan and asks once; false when the run stops here with nothing to do: no step, or only manual steps and no terminal to ask on. A plan of handed and manual steps changes nothing until a step asks its own question, so it needs no y.
    private func printAndAsk(
        _ plan: SetupPlan, _ input: PlanInput, pipedFlag: String?, _ temps: TempFiles,
    ) throws -> Bool {
        let steps = plan.steps
        guard !steps.isEmpty else {
            let red = input.read.checks.count(where: \.isRed)
            write(red == 0
                ? "\n\(paint(.green, "Nothing to do: the setup changed nothing."))\n"
                : "\nThe setup changed nothing: \(noStepNote(red))\n")
            return false
        }
        printSteps("Plan", steps)
        try printChanges(plan.changes, temps)
        if steps.contains(where: { $0.handedLine == nil && !$0.isManual }) {
            try askToApply(input.terminal, pipedFlag: pipedFlag)
        } else if input.terminal == nil, steps.contains(where: \.isManual) {
            write("\nRun `bunx devsite init` in a terminal to be guided through it.\n")
            return false
        }
        return true
    }

    /// False when a root step failed.
    private func runPlan(_ plan: SetupPlan) async throws -> Bool {
        do {
            return try await runSteps(plan.steps, afterRoot: plan.afterRoot)
        } catch let failure as StepFailure {
            throw StopError("\ndevsite setup failed: \(failure.message)")
        }
    }

    private func printDryRun(_ plan: SetupPlan, _ input: PlanInput, _ temps: TempFiles) throws {
        let (steps, changes) = (plan.steps, plan.changes)
        if steps.isEmpty {
            let red = input.read.checks.count(where: \.isRed)
            write("\n--dry-run: \(red == 0 ? "nothing to do." : noStepNote(red))\n")
        } else {
            printSteps("Plan", steps)
        }
        guard changes.isEmpty else {
            write("\n--dry-run: would change \(plural(changes.count, "file", "files")).\n")
            try printDiff(changes, temps)
            return
        }
        guard let caddy = input.caddy else { return }
        write("\n--dry-run: \(caddy.upToDateNote); nothing to write.\n")
    }

    /// A file devsite writes whole holds nothing of the user's, so the plan names it in one line; --dry-run prints its diff.
    private func printChanges(_ changes: [FileChange], _ temps: TempFiles) throws {
        let shown = changes.filter { $0.generated == nil }
        if !shown.isEmpty {
            try printDiff(shown, temps)
        }
        let named = changes.compactMap { change in
            change.generated.map { "  \(change.rel) — \($0), \(exists(change.abs) ? "rewritten" : "new")\n" }
        }
        if !named.isEmpty {
            write("\n\(named.joined())")
        }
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

    /// A check the run just tried to fix points at that step: its fix line would send the user back to this same run; a manual step the user skipped keeps its check's fix. A check that waits on a step handed to the user reports that step: a green one reads the config Caddy had before the run. True when a red check waits on the user, so a script that runs the setup sees the failure.
    private func printChecksAfter(
        _ steps: [Step], _ settings: Settings, before caddy: CaddyPlan?,
    ) async -> Bool {
        let found = await findCaddyAndStorage(settings, after: caddy)
        let after = await readMachine(settings, found, for: .setup).checks
        func step(for check: Check, where matches: (Step) -> Bool) -> Int? {
            check.hasStep ? steps.firstIndex { matches($0) && $0.fixes.contains(check.id) } : nil
        }
        func handedStep(_ check: Check) -> Int? {
            step(for: check) { $0.handedLine != nil }
        }
        let checksAfter = after.map { check -> Check in
            var changed = check
            if let index = handedStep(check) {
                if check.isRed {
                    changed.state = .red(fix: "do step \(index + 1) below")
                } else {
                    changed.state = .skipped
                    changed.detail = "waits on step \(index + 1) below"
                }
            } else if check.isRed, let index = step(for: check, where: { $0.handedLine == nil && !$0.isManual }) {
                let text = steps[index].text
                changed.state = .red(fix: "read the output of the step \"\(text)\" above: it ran and this is still red")
            }
            return changed
        }
        printSection("Checks after this run", checksAfter)
        printNextSteps(steps)
        if let caddy {
            await printPhoneSteps(caddy, after: steps)
        }
        let waits = steps.contains { $0.handedLine != nil && !$0.fixes.isEmpty }
        let red = checksAfter.filter(\.isRed)
        if red.isEmpty {
            if !waits {
                write("\nFrom now on, run `bun dev` in any project; it needs no sudo.\n")
            }
        } else if !red.contains(where: \.hasStep) {
            // A red check can follow from one that has a step, so the note waits until none is left.
            let note = noStepNote(red.count)
            write(waits ? "\nN\(note.dropFirst())\n" : "\nThe steps are done, but \(note)\n")
        }
        return red.contains { handedStep($0) != nil }
    }
}

/// What the setup says of the checks that stay red with no step of its own for them.
private func noStepNote(_ red: Int) -> String {
    red == 1
        ? "no step fixes the red check above. Follow the fix shown under it."
        : "no step fixes the \(red) red checks above. Follow the fix shown under each."
}
