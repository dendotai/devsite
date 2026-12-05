// `devsite setup`: runs the checks `doctor` runs, plans a step for each red check it can fix, prints the plan, asks once, runs the steps, and checks again (ADR 0007). `bunx devsite init` installs devsite.app and runs it with init's flags.
import DevsiteNode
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
            switch name {
            case "--ca": options.caRoot = value
            case "--tailscale-secret": options.tailscaleSecret = value
            default:
                switch PeerPort.parse(value) {
                case let .success(peer): options.peerPort = peer
                case let .failure(error): return .failure(error)
                }
            }
        }
        return .success(options)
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

    /// The checks `doctor` runs, without this repo's, and the program the node runs on, for the firewall step.
    private func readChecks(_ settings: Settings) async -> (checks: [Check], runtime: String?) {
        let node = await readNode()
        var checks = nodeChecks(node)
        switch findCaddy(settings) {
        case let .unknown(why):
            checks.append(.red("devsite knows this machine's Caddy install", why, fix: unknownFix()))
        case let .known(install):
            await checks += caddyChecks(
                install, findStorage(install),
                cert: certTarget(node), runManual: settings.caddyRunManual, loadFix: nil,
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
        return (checks, runtime)
    }

    /// The flags of the steps #226 brings, which this version cannot run yet.
    private func refuseLaterFlags(_ options: SetupOptions) -> Bool {
        let flag = options.caRoot != nil ? "--ca" : options.tailscaleSecret != nil ? "--tailscale-secret" : nil
        guard let flag else { return false }
        writeError("devsite setup \(flag) - is not in this version of devsite yet; nothing changed.\n")
        return true
    }

    func setup(_ options: SetupOptions) async -> Int32 {
        if refuseRoot() || refuseLaterFlags(options) {
            return 1
        }
        do {
            return try await runSetup(options) ? 0 : 1
        } catch {
            writeError("\((error as? StopError)?.message ?? String(describing: error))\n")
            return 1
        }
    }

    /// True when every step ran; a stop throws its message.
    private func runSetup(_ options: SetupOptions) async throws -> Bool {
        let peer = try await peerToSaveLater(options)
        removeDeadRunsTempFiles()
        let settings = try readSettings(self).get()
        write("\(paint(.bold, "devsite setup"))\n")
        let (checks, runtime) = await readChecks(settings)
        printSection("Checks", checks)
        let repairs = Set(checks.filter(\.isRed).compactMap(\.repair))
        let steps = sortSteps(nodeSteps(repairs, runtime: runtime))
        if options.dryRun {
            if steps.isEmpty {
                write("\n--dry-run: nothing to do.\n")
            } else {
                printSteps("Plan", steps)
            }
            return true
        }
        guard !steps.isEmpty else {
            write("\n\(paint(.green, "Nothing to do: the setup changed nothing."))\n")
            try await saveAndReport(peer)
            return true
        }
        printSteps("Plan", steps)
        try askToApply()
        let rootSucceeded: Bool
        do {
            rootSucceeded = try await runSteps(steps)
        } catch let failure as StepFailure {
            throw StopError("\ndevsite setup failed: \(failure.message)")
        }
        try await saveAndReport(peer)
        await printChecksAfter(steps, settings)
        return rootSucceeded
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

    private func askToApply() throws {
        guard isatty(STDIN_FILENO) == 1 else {
            throw StopError("""
            stdin is not a TTY — cannot ask for confirmation; nothing changed. \
            Run interactively, or use --dry-run to inspect the plan.
            """)
        }
        guard confirm("\n\(paint(.bold, "Apply these changes?"))", defaultYes: true) else {
            throw StopError("Stopped — nothing changed.")
        }
    }

    /// A check the run just tried to fix points at that step: its fix line would send the user back to this same run.
    private func printChecksAfter(_ steps: [Step], _ settings: Settings) async {
        let after = await readChecks(settings).checks
        let ran = Dictionary(steps.compactMap { step in step.repair.map { ($0, step.text) } }) { first, _ in first }
        let checksAfter = after.map { check -> Check in
            guard check.isRed, let repair = check.repair, let text = ran[repair] else { return check }
            var changed = check
            changed.state = .red(fix: "read the output of the step \"\(text)\" above: it ran and this is still red")
            return changed
        }
        printSection("Checks after this run", checksAfter)
        if !checksAfter.contains(where: \.isRed) {
            write("\nFrom now on, run `bun dev` in any project; it needs no sudo.\n")
        }
    }
}
