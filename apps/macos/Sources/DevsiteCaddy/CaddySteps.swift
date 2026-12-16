// The setup's steps for Caddy, in the one order they work in: the install, the write of devsite's files, the import of `--ca -`'s root, then the start or the load of Caddy, which reads both, the restart, and the trust of its root. This file alone decides whether a setup run starts, loads, or restarts Caddy or leaves that to the user.
import DevsiteMachine
import DevsiteSteps
import Foundation

/// Who changes the Caddy process: the user, where the caddy.run setting hands it over (ADR 0004); root, in the one sudo call, for a Caddy that runs as root (ADR 0002); else the run itself.
enum CaddyActor {
    case user
    case root
    case run

    init(_ install: KnownInstall, manual: Bool) {
        self = manual ? .user : install.user == .root ? .root : .run
    }
}

/// What a run does to the Caddy process. A start reads the files and the root written before it, so a run that starts Caddy needs no load and no restart.
private enum ProcessChange {
    case start
    case running(loads: Bool, restart: Restart?)
}

private enum Restart {
    case importedRoot
    case upgradedProgram
}

/// main: every step but the firewall's, which the setup runs after the node's. The trust step is the last of them.
package struct CaddySteps {
    package var main: [Step] = []
    package var firewall: [Step] = []
    /// The file the trust step's command marks when macOS refuses the trust for no user interaction.
    var trustRefusedMarker: String?
}

private func processChange(_ plan: CaddyPlan, _ needed: Set<CheckId>, chainRed: Bool) -> ProcessChange {
    if needed.contains(.caddyAdmin) {
        return .start
    }
    let loads = plan.userFile != nil && (!plan.changes.isEmpty || needed.contains(anyOf: .caddyLoad))
    // Again on a rerun of `--ca -` while Caddy still serves another root.
    let servesOldRoot = plan.rootPiped && (plan.caImport != nil || chainRed) && plan.install.running != nil
    let restart: Restart? = servesOldRoot ? .importedRoot : needed.contains(.caddyProgram) ? .upgradedProgram : nil
    return .running(loads: loads, restart: restart)
}

extension Context {
    /// checks: as read before the run.
    package func caddySteps(_ plan: CaddyPlan, _ checks: [Check], _ temps: TempFiles) async -> CaddySteps {
        let needed = caddyNeeds(plan, checks, temps)
        let change = processChange(plan, needed, chainRed: checks.contains { $0.id == .caddyChain && $0.isRed })
        var steps: [Step] = []
        if needed.contains(.caddyInstalled) {
            steps.append(Step(
                text: "install Caddy with Homebrew", fixes: [.caddyInstalled],
                action: .run(inTerminal(["brew", "install", "caddy"])),
            ))
        }
        if !plan.changes.isEmpty {
            steps.append(writeStep(plan, temps))
        }
        if let caImport = plan.caImport {
            steps.append(importStep(caImport))
        }
        await steps += processSteps(change, plan)
        var result = CaddySteps(main: steps, firewall: caddyFirewallSteps(needed, plan.install))
        // A start handed to the user leaves Caddy down, so the trust waits for the next run.
        if needed.contains(.caddyTrust), !(plan.manual && needed.contains(.caddyAdmin)) {
            let trust = trustStep(rootFile: rootFileToTrust(plan), temps)
            result.main.append(trust.step)
            result.trustRefusedMarker = trust.refusedMarker
        }
        return result
    }

    /// The start, or the load, the requests, and the restart of a Caddy that runs.
    private func processSteps(_ change: ProcessChange, _ planned: CaddyPlan) async -> [Step] {
        var plan = planned
        let requests = plan.adminOps.isEmpty ? [] : [adminOpsStep(plan)]
        guard case let .running(loads, restart) = change else { return [startStep(plan)] + requests }
        var steps: [Step] = []
        if loads, let userFile = plan.userFile {
            plan.dropped = await droppedRoutes(plan)
            steps.append(loadStep(plan, userFile))
        }
        steps += requests
        switch restart {
        case .importedRoot: steps.append(restartStep(plan))
        case .upgradedProgram: steps.append(upgradeRestartStep(plan))
        case nil: break
        }
        return steps
    }

    /// The checks this run has a step for. A Caddy the setup prints the JSON for gets no load. The trust check read the old root, so an imported root decides the trust step.
    private func caddyNeeds(_ plan: CaddyPlan, _ checks: [Check], _ temps: TempFiles) -> Set<CheckId> {
        var needed = checks.needingStep
        if plan.printsJson {
            needed.subtract(.caddyLoad)
        }
        if let caImport = plan.caImport {
            if isTrusted(temps.write(caImport.root.certPem)) {
                needed.remove(.caddyTrust)
            } else {
                needed.insert(.caddyTrust)
            }
        }
        return needed
    }

    // MARK: - The write

    private func writeStep(_ plan: CaddyPlan, _ temps: TempFiles) -> Step {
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
        let write = ConfigWrite(changes: plan.changes, userFile: plan.userFile, keepsOriginal: true)
        var step = Step(
            text: "write \(plural(plan.changes.count, "file", "files")) in \(plan.install.caddyDir)",
            details: details, fixes: [], action: writeConfig(write, plan.install, temps),
        )
        step.planNote = ", as the diff below shows"
        return step
    }

    // MARK: - The start, the load, and the restart

    private func handedDetail(_ action: String) -> String {
        "\(manualNote("caddy.run")), so init does not \(action) it"
    }

    /// Caddy serves nothing while its admin API is down, so the start drops no live route; the new process reads the files written above.
    private func startStep(_ plan: CaddyPlan) -> Step {
        switch CaddyActor(plan.install, manual: plan.manual) {
        case .user:
            return Step(
                text: "start Caddy yourself, so it reads devsite's files", details: [handedDetail("start")],
                fixes: .caddyStart, action: .handed("make Caddy's admin API answer on \(adminBase)"),
            )
        case .root:
            return Step(text: "start Caddy as root", fixes: .caddyStart, action: .root([
                RootCommand(["brew", "services", "start", "caddy"]), waitForAdminCommand(),
            ]))
        case .run:
            let log = plan.install.log ?? "Caddy's log"
            return Step(text: "start Caddy as you", fixes: .caddyStart, action: .run {
                try await inTerminal(["brew", "services", "start", "caddy"])()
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
    }

    /// `caddy reload` adapts a Caddyfile and posts the config to the running Caddy's admin API, whatever service manager runs Caddy.
    func reload(_ install: KnownInstall, _ userFile: String, by actor: CaddyActor) -> StepAction {
        let adapter = install.config.caddyfilePath == nil ? [] : ["--adapter", "caddyfile"]
        let command = ["caddy", "reload", "--config", userFile] + adapter
        return switch actor {
        case .user: .handed(shellLine(command))
        case .root: .root([RootCommand(command)])
        case .run: .run(inTerminal(command))
        }
    }

    private func loadStep(_ plan: CaddyPlan, _ userFile: String) -> Step {
        let actor = CaddyActor(plan.install, manual: plan.manual)
        let action = reload(plan.install, userFile, by: actor)
        if case .user = actor {
            return Step(
                text: "reload Caddy yourself, so it reads the files written above",
                details: [handedDetail("reload")] + plan.dropped, fixes: .caddyLoad, action: action,
            )
        }
        return Step(
            text: "load the Caddy config through Caddy's admin API", details: plan.dropped, fixes: .caddyLoad,
            action: action,
        )
    }

    private func adminOpsStep(_ plan: CaddyPlan) -> Step {
        Step(
            text: "add devsite's route to Caddy through its admin API",
            details: plan.adminOps.map(\.planLine) + (plan.restartNote.map { [$0] } ?? []),
            fixes: .caddyLoad, action: .run { try await sendOps(plan.adminOps) },
        )
    }

    /// A reload makes a new intermediate but keeps serving the certificates Caddy holds in memory, so only a restart serves the imported root.
    private func restartStep(_ plan: CaddyPlan) -> Step {
        if plan.manual {
            return Step(
                text: "restart Caddy yourself, so it serves certificates from the imported root",
                details: [handedDetail("restart")], fixes: [],
                action: .handed("restart Caddy: a reload keeps serving the certificates Caddy holds in memory"),
            )
        }
        return Step(text: "restart Caddy, so it serves certificates from the imported root", fixes: [], action: .run {
            try await restartCaddy(plan.install, then: """
            then pipe the root into `bunx devsite init --ca -` again: it \
            restarts Caddy.
            If you run Caddy another way, set caddy.run to "manual" in \(settingsFile), restart Caddy that way, \
            then run `bunx devsite doctor`.
            """)
        })
    }

    /// A restart runs the program Homebrew installed in place of the one a `brew upgrade` deleted. devsite restarts only Homebrew's Caddy, and none the caddy.run setting hands to the user.
    private func upgradeRestartStep(_ plan: CaddyPlan) -> Step {
        let text = "restart Caddy, so it runs the installed program"
        guard case .homebrew = plan.install.kind, !plan.manual else {
            return Step(text: "\(text), yourself", fixes: [.caddyProgram], action: .handed("restart Caddy"))
        }
        return Step(text: text, fixes: [.caddyProgram], action: .run {
            try await restartCaddy(plan.install, then: "then run `bunx devsite init` again.")
        })
    }

    /// Restarts Homebrew's Caddy and waits for its admin API. then: what the user does after they read the log of a Caddy that does not answer.
    private func restartCaddy(_ install: KnownInstall, then next: String) async throws {
        guard runInTerminal("brew", ["services", "restart", "caddy"]) == 0, await waitForCaddyAdmin() else {
            throw StepFailure("""
            Caddy did not answer within \(formatSeconds(adminWait)) s of its restart. See \
            \(install.log ?? "Caddy's log"), \(next)
            """)
        }
    }

    // MARK: - The firewall

    /// Allows the running Caddy's resolved path, and drops the entries of Caddy Cellar paths a `brew upgrade` deleted, so the list does not grow with each upgrade.
    private func caddyFirewallSteps(_ needed: Set<CheckId>, _ install: KnownInstall) -> [Step] {
        guard needed.contains(.caddyFirewall), let binary = install.running?.binary else { return [] }
        let gone = firewall.list.map(\.path).filter { $0.contains("/Cellar/caddy/") && !exists($0) }
        let removes = gone.map { RootCommand([firewall.program, "--remove", $0]) }
        let step = Step(
            text: "let other machines reach Caddy through the macOS firewall",
            fixes: [.caddyFirewall],
            action: .root(removes + firewallAllowCommands(resolvedPath(binary))),
        )
        return [step]
    }
}
