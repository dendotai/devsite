// The setup's plan: what `--ca -` and `--tailscale-secret -` read from stdin, and the steps for the checks that are not green, in the order they run.
import DevsiteMachine
import DevsiteSteps
import Foundation

/// What `--ca -` or `--tailscale-secret -` read from stdin.
struct Piped {
    var caRoot: CaRoot?
    var secret: String?
}

/// The Caddy install the setup found, with its storage and what the setup does to its config.
struct PlannedCaddy {
    let install: KnownInstall
    let storage: Storage
    let plan: CaddyPlan
}

/// The checks `doctor` runs, the program the node runs on, for the firewall step, and devsite's dnsmasq, for its step.
struct ChecksRead {
    let checks: [Check]
    let runtime: String?
    let dnsmasq: Dnsmasq?
}

/// What the plan is made from. terminal: where a manual step asks.
struct PlanInput {
    let read: ChecksRead
    let caddy: PlannedCaddy?
    let settings: Settings
    let piped: Piped
    let caImport: CaImport?
    let terminal: Int32?
}

/// The steps, and what the run reads after them: devsite's root files to name and diff (dnsmasq's and the Caddy firewall watcher's), the IP devsite's dnsmasq answers on once its step runs, and the file the trust step marks when macOS refuses it.
struct SetupPlan {
    let steps: [Step]
    let rootFileChanges: [FileChange]
    let dnsmasqIp: String?
    let trustRefusedMarker: String?
}

extension Context {
    /// The steps as the checks after the run name them: a trust macOS refused for no one at the screen is a step handed to the user.
    func stepsAfterRun(_ plan: SetupPlan) -> [Step] {
        guard plan.trustRefusedMarker.flatMap(readText)?.hasPrefix("refused") == true else { return plan.steps }
        return plan.steps.map { $0.fixes.contains(.caddyTrust) && $0.isRoot ? trustHanded($0) : $0 }
    }

    /// Reads stdin for `--ca -` or `--tailscale-secret -`; a keyboard there has nothing to pipe, so the setup stops rather than wait.
    func readPiped(_ options: SetupOptions) throws -> Piped {
        guard let flag = options.pipedFlag else { return Piped() }
        if stdinIsTerminal() {
            throw StopError(flag == "--ca"
                ? """
                --ca - reads the CA root from standard input: pipe it in, \
                as `devsite ca export` on another machine prints it
                """
                : """
                --tailscale-secret - reads the secret from standard input. \
                Pipe it in, for example from your password manager's command line.
                """)
        }
        let text = String(bytes: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if flag == "--ca" {
            switch parseCaRoot(text) {
            case let .success(root): return Piped(caRoot: root)
            case let .failure(error): throw StopError("\(error.message); nothing changed.")
            }
        }
        let secret = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOauthSecret(secret) else {
            throw StopError("""
            standard input needs one Tailscale OAuth client secret, which starts with tskey-client-; nothing changed.
            """)
        }
        return Piped(secret: secret)
    }

    /// nil when the storage already holds the piped root; the refusal stops the setup before it prints anything.
    func planImport(_ root: CaRoot?, _ caddy: PlannedCaddy?, _ settings: Settings) throws -> CaImport? {
        guard let root else { return nil }
        guard let caddy else {
            throw StopError("""
            devsite does not know this machine's Caddy install, so init --ca has no storage to import into; \
            nothing changed.
            """)
        }
        if let refusal = caImportRefusal(caddy.install, caddy.storage, manual: settings.caddyRunManual) {
            throw StopError("\(refusal); nothing changed.")
        }
        return caddy.storage.root.flatMap { planCaImport(root, $0) }
    }

    /// A step for each check the setup can fix that is not green: a trust check with no CA yet counts, since the trust step has Caddy make it. A piped secret replaces the one in the Keychain, as for a secret made anew. The trust check read the old root, so an imported root decides the trust step.
    private func checksNeedingStep(_ input: PlanInput, _ temps: TempFiles) -> Set<CheckId> {
        var needed = Set(input.read.checks.filter { $0.hasStep && !$0.isGreen }.map(\.id))
        if input.piped.secret != nil {
            needed.insert(.tailscaleSecret)
        }
        if let caImport = input.caImport {
            let cert = temps.write(caImport.root.certPem)
            if exec("security", ["verify-cert", "-c", cert, "-p", "ssl"], seconds: TimeLimit.slow).status == 0 {
                needed.remove(.caddyTrust)
            } else {
                needed.insert(.caddyTrust)
            }
        }
        return needed
    }

    /// A start would run Homebrew's Caddyfile, so a Caddy with no Caddyfile gets none; one the setup prints the JSON for gets no load either. `--ca -` restarts a running Caddy after an import, and again on a rerun while Caddy still serves another root. A start handed to the user leaves Caddy down, so the trust waits for the next run.
    private func caddyPart(
        _ caddy: PlannedCaddy, _ input: PlanInput, _ needed: inout Set<CheckId>, _ temps: TempFiles,
    ) async -> (steps: [Step], trust: TrustStep?) {
        if caddy.install.config.caddyfilePath == nil {
            needed.remove(.caddyAdmin)
        }
        if caddy.plan.printsJson {
            needed.subtract(.caddyLoad)
        }
        var plan = caddy.plan
        if loadsConfig(plan, needed) {
            plan.dropped = await droppedRoutes(plan)
        }
        let manual = input.settings.caddyRunManual
        let chainRed = input.read.checks.contains { $0.id == .caddyChain && $0.isRed }
        var steps = caddyWriteSteps(plan, caddy.install, needed, temps: temps)
            + (input.caImport.map { [importStep($0)] } ?? [])
            + caddyLoadSteps(plan, caddy.install, needed, manual: manual)
        if input.piped.caRoot != nil, input.caImport != nil || chainRed, caddy.install.running != nil,
           !needed.contains(.caddyAdmin)
        {
            steps.append(restartStep(caddy.install, manual: manual))
        } else if needed.contains(.caddyProgram), !needed.contains(.caddyAdmin) {
            steps.append(upgradeRestartStep(caddy.install, manual: manual))
        }
        guard needed.contains(.caddyTrust), !(manual && needed.contains(.caddyAdmin)) else { return (steps, nil) }
        let inStorage = caddy.storage.root.map(rootCrt(in:)).flatMap { exists($0) ? $0 : nil }
        return (steps, trustStep(rootFile: input.caImport.map { rootCrt(in: $0.storageRoot) } ?? inStorage, temps))
    }

    func planSteps(_ input: PlanInput, _ temps: TempFiles) async -> SetupPlan {
        var needed = checksNeedingStep(input, temps)
        var caddy: (steps: [Step], trust: TrustStep?) = ([], nil)
        if let found = input.caddy {
            caddy = await caddyPart(found, input, &needed, temps)
        }
        let dnsmasq = input.read.dnsmasq
        let dnsmasqPlan = needed.contains(anyOf: .dnsmasqRun) ? dnsmasq.map { planDnsmasq($0, temps) } : nil
        let node = nodeSteps(needed, runtime: input.read.runtime)
        let watcher = caddyFirewallWatcherSteps(needed, input.caddy?.install, temps)
        let steps = node.filter { !$0.isRoot } + caddy.steps + (caddy.trust.map { [$0.step] } ?? [])
            + node.filter(\.isRoot) + caddyFirewallSteps(needed, input.caddy?.install) + watcher.steps
            + (dnsmasqPlan?.steps ?? []) + secretSteps(needed, piped: input.piped.secret, terminal: input.terminal)
        return SetupPlan(
            steps: sortSteps(steps), rootFileChanges: watcher.changes + (dnsmasqPlan?.changes ?? []),
            dnsmasqIp: dnsmasqPlan == nil ? nil : dnsmasq?.ip, trustRefusedMarker: caddy.trust?.refusedMarker,
        )
    }
}
