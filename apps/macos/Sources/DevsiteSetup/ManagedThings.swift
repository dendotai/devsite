// The list of the things devsite manages on this machine: the node, the Tailscale secret, Caddy, the Caddy firewall watcher, and dnsmasq. `doctor`, the setup, and `uninstall` go through it, and each entry is a call into the module that owns the thing; only the removal of devsite's own directories, which hold files of several things, is here. The list of their checks is MachineReading.swift, which the start from Finder and the start after an update read too.
import DevsiteCaddy
import DevsiteDaemons
import DevsiteMachine
import DevsiteSteps
import Foundation

/// What the plan is made from. terminal: where a manual step asks.
struct PlanInput {
    let read: MachineReading
    let caddy: CaddyPlan?
    let piped: Piped
    let terminal: Int32?
}

/// The steps and the files they write. caddy: what the checks after the run read of Caddy's steps. afterRoot: what waits for the root steps, before a manual step asks.
struct SetupPlan {
    let steps: [Step]
    let changes: [FileChange]
    let caddy: CaddySteps?
    let afterRoot: () async -> Void
}

/// What uninstall asks about after devsite's own files. Read before devsite's own files go: the node answers for the other machines only while it runs, and the settings and the secret go with devsite's files. route: its question comes once the user says yes to the plan and before its steps run, because the steps delete the secret the route's deletion needs.
struct SharedPlan {
    let route: RouteRemoval?
    let items: [SharedItem]
}

extension Context {
    /// The lines of `doctor`'s Setup section.
    func describeThings(_ reading: MachineReading) -> [String] {
        ["devsite's files: \(supportDir)", "devsite's settings: \(settingsFile)"]
            + describeNode() + [describe(reading.secret)] + describe(reading.caddy)
            + ["dnsmasq: \(describe(reading.dns))"] + describeRootDaemons()
    }

    /// The steps for the checks that are not green.
    func planThings(_ input: PlanInput, _ temps: TempFiles) async -> SetupPlan {
        let needed = input.read.checks.needingStep
        let node = nodeSteps(needed, runtime: input.read.nodeRuntime)
        var caddy: CaddySteps?
        if let plan = input.caddy {
            caddy = await caddySteps(plan, input.read.checks, temps)
        }
        let watcher = needed.contains(.caddyFirewallWatcher)
            ? input.read.caddy.homebrewPrefix.map { planCaddyFirewallWatcher(prefix: $0, temps) } : nil
        let dnsmasq = needed.contains(anyOf: .dnsmasqRun) ? input.read.dns.dnsmasq : nil
        let dnsmasqPlan = dnsmasq.map { planDnsmasq($0, temps) }
        let secret = secretSteps(needed, input.read.secret, piped: input.piped.secret, terminal: input.terminal)
        let steps = node.filter { !$0.isRoot } + (caddy?.main ?? [])
            + node.filter(\.isRoot) + (caddy?.firewall ?? [])
            + (watcher?.steps ?? []) + (dnsmasqPlan?.steps ?? []) + secret
        return SetupPlan(
            steps: sortSteps(steps),
            changes: (input.caddy?.changes ?? []) + (watcher?.changes ?? []) + (dnsmasqPlan?.changes ?? []),
            caddy: caddy,
            // The node takes the route only once dnsmasq answers, so the secret prompt and the report on a piped secret wait for dnsmasq.
            afterRoot: {
                if let dnsmasq {
                    await waitForDnsmasq(dnsmasq.ip)
                }
                if input.piped.secret != nil {
                    await reportRoute()
                }
            },
        )
    }

    /// What the setup wrote that is devsite's alone; one y removes all of it.
    func planRemoval() -> [Step] {
        sortSteps([removeNodeStep(), removeHomeFilesStep()].compactMap(\.self) + removeRootFilesSteps()
            + [removeSecretStep()].compactMap(\.self))
    }

    /// The things the user or other machines also use.
    func planShared(_ temps: TempFiles) async -> SharedPlan {
        let route = await planRouteRemoval()
        return await SharedPlan(route: route, items: caddyItems(temps) + dnsmasqItems())
    }

    private func removeHomeFilesStep() -> Step? {
        let dirs = [supportDir, (nodeLog as NSString).deletingLastPathComponent].filter(exists)
        guard !dirs.isEmpty else { return nil }
        return Step(
            text: "remove devsite's files in your home folder: its state, settings and log",
            details: dirs, fixes: [],
            action: .run {
                for dir in dirs {
                    try? FileManager.default.removeItem(atPath: dir)
                }
            },
        )
    }

    /// devsite's root LaunchDaemons and files, then the firewall entries devsite added, removed in the one sudo call. The directory of the root files holds the records of those entries, so it goes last in the last step: a removal that fails ends that step's chain and keeps the records for the next run.
    private func removeRootFilesSteps() -> [Step] {
        var removals = [removeCaddyFirewallWatcher(), removeDnsmasq(), removeFirewallEntries()].compactMap(\.self)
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
