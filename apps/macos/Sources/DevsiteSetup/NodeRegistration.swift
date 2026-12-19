// The devsite node on this machine (ADR 0005, ADR 0007): devsite.app registers it as its own login item, and the macOS firewall lets other machines reach it. This file holds its checks, which `doctor` runs first, the setup's steps, which also remove the node as devsite 2.0 installed it, and its removal.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps
import Foundation

/// devsite 2.0 ran a copy of the CLI in Application Support, started by this LaunchAgent.
private let launchAgentLabel = "ai.den.devsite.node"

private let nodeWaitSeconds = 5.0

extension CheckId {
    static let nodeAnswers = CheckId("node-answers")
    static let nodeVersion = CheckId("node-version")
    static let nodeApp = CheckId("node-app")
    static let nodeFirewall = CheckId("node-firewall")
    static let nodeProjects = CheckId("node-projects")
}

extension Set<CheckId> {
    /// What a start of the devsite node from devsite.app changes.
    static let nodeStart: Set = [.nodeAnswers, .nodeVersion, .nodeApp]
}

extension Context {
    /// The lines `doctor` prints above the checks.
    func describeNode() -> [String] {
        ["devsite.app: \(pathOrMissing(appPath, "not installed"))", "devsite node log: \(nodeLog)"]
    }

    /// A project whose devsite is newer than the node may need what the node lacks.
    func nodeChecks(_ node: NodeAnswer) -> [Check] {
        let label = "the devsite node answers on \(nodeAddress)"
        guard case let .answered(status) = node else {
            guard case let .failed(why) = node else { return [] }
            let fix = "\(initFix); the devsite node's log is \(nodeLog)"
            return [.red(.nodeAnswers, label, why, fix: fix, hasStep: true)]
        }
        let versionLabel = "the devsite node runs devsite \(devsiteVersion) or newer"
        var checks: [Check] = [
            .green(.nodeAnswers, label, "devsite \(status.version), pid \(status.pid)"),
            isOlder(status.version, devsiteVersion)
                ? .red(.nodeVersion, versionLabel, "it runs \(status.version)", fix: initFix, hasStep: true)
                : .green(.nodeVersion, versionLabel),
            appCheck(status.runtime),
        ]
        if let runtime = status.runtime, status.answersOnTailnet == false {
            checks += firewallChecks(runtime)
        }
        let newer = status.projects.sorted { $0.key < $1.key }
            .filter { !$0.value.devsiteVersion.isEmpty && isOlder(status.version, $0.value.devsiteVersion) }
        let projectsLabel = "no project runs a devsite newer than the devsite node"
        if let first = newer.first {
            checks.append(.red(
                .nodeProjects, projectsLabel,
                newer.map { "\($0.key) runs \($0.value.devsiteVersion)" }.joined(separator: ", "),
                fix: "the devsite node updates itself; \(initFix) in \(first.value.folder) to update it at once",
            ))
        } else {
            checks.append(.green(.nodeProjects, projectsLabel))
        }
        return checks
    }

    /// The app holds the node's identity: macOS names devsite in Login Items, and only the signed app reads the Tailscale secret with no prompt (#180).
    private func appCheck(_ runtime: String?) -> Check {
        let label = "the devsite node runs from devsite.app, signed by devsite"
        guard runsFromApp(runtime) else {
            return .red(.nodeApp, label, "it runs from \(runtime ?? "an older devsite")", fix: initFix, hasStep: true)
        }
        return signedByDevsite(appPath)
            ? .green(.nodeApp, label)
            : .red(.nodeApp, label, "\(appPath) is not signed by devsite's Team ID", fix: initFix, hasStep: true)
    }

    /// The macOS firewall lists a program it blocks as "Block incoming connections", and a program nobody answered its prompt for stays listed that way, as under launchd (#126). The node then still answers on 127.0.0.1, and no other machine reaches it. A path the firewall does not list reads as permitted, and so does a signed program the firewall lets through while it lists it as blocked, which is why the check also needs the failed call.
    private func firewallChecks(_ runtime: String) -> [Check] {
        guard firewall.isOn else { return [] }
        let label = "the macOS firewall lets other machines reach the devsite node"
        let blocked = Check.red(.nodeFirewall, label, "it blocks \(runtime)", fix: initFix, hasStep: true)
        return [firewall.blocks(runtime) ? blocked : .green(.nodeFirewall, label)]
    }
}

extension Context {
    private var launchAgentPlist: String {
        "\(home)/Library/LaunchAgents/\(launchAgentLabel).plist"
    }

    private var launchAgentProgramDir: String {
        "\(supportDir)/node"
    }

    private var nodeWait: Double {
        env.devsite.nodeWait ?? nodeWaitSeconds
    }

    /// Polls the node until it answers or stops answering, as `answering` asks, or the wait ends; the last answer.
    private func waitForNode(answering: Bool) async -> NodeAnswer {
        let deadline = Date().addingTimeInterval(nodeWait)
        while true {
            let answer = await readNode()
            if answer.isAnswered == answering || Date() >= deadline {
                return answer
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// macOS refuses SMAppService's register from a program a shell started, so the app's launcher runs through `open`; -W waits until it exits.
    private func launchApp(_ args: [String]) {
        _ = exec("open", ["-W", "-a", appPath, "--args"] + args, seconds: TimeLimit.slow)
    }

    /// launchctl and the app's launcher stop a node by SIGTERM, which closes it and tells each follower it is going, so a follower starts a takeover (ADR 0005). A node that still answers after both is no node devsite started. Then devsite 2.0's LaunchAgent goes. rerun: the command the user runs again once they stop that node.
    private func stopNode(rerun: String) async throws {
        _ = exec("launchctl", ["bootout", "gui/\(userId)/\(launchAgentLabel)"], seconds: TimeLimit.slow)
        if exists(appPath) {
            launchApp(["unregister"])
        }
        if case let .answered(old) = await waitForNode(answering: false) {
            throw StepFailure("""
            process \(old.pid) (devsite \(old.version)) holds \(nodeAddress), and devsite.app did not start it. \
            Stop it, then run \(rerun) again.
            """)
        }
        try? FileManager.default.removeItem(atPath: launchAgentPlist)
        try? FileManager.default.removeItem(atPath: launchAgentProgramDir)
    }

    private func startNodeAtLogin() async throws {
        // Checked before the old node stops, so a machine with no app keeps the node it has.
        guard exists(appNode) else {
            throw StepFailure("\(appPath) is missing. Run `bunx devsite init`, which installs it.")
        }
        try await stopNode(rerun: "`bunx devsite init`")
        launchApp(["register"])
        guard case .answered = await waitForNode(answering: true) else {
            throw StepFailure(
                "the devsite node did not answer within \(formatSeconds(nodeWait)) s. See its log: \(nodeLog)",
            )
        }
    }

    /// The steps for the node's red checks. runtime: the program the node runs on, which the firewall step lets through.
    func nodeSteps(_ needed: Set<CheckId>, runtime: String?) -> [Step] {
        var steps: [Step] = []
        if needed.contains(anyOf: .nodeStart) {
            steps.append(Step(
                text: "start the devsite node at login, as you", fixes: .nodeStart, action: .run(startNodeAtLogin),
            ))
        }
        if needed.contains(.nodeFirewall), let runtime {
            steps.append(Step(
                text: "let other machines reach the devsite node through the macOS firewall",
                fixes: [.nodeFirewall],
                action: .root(firewallAllowCommands(runtime)),
            ))
        }
        return steps
    }

    /// Stops the node and removes devsite.app, for `uninstall`; nil when neither the app nor devsite 2.0's LaunchAgent is there.
    func removeNodeStep() -> Step? {
        let files = [appPath, launchAgentPlist].filter(exists)
        guard !files.isEmpty else { return nil }
        return Step(
            text: "stop the devsite node, unregister it, and remove devsite.app", details: files, fixes: [],
            action: .run {
                try await stopNode(rerun: "`bunx devsite uninstall`")
                try? FileManager.default.removeItem(atPath: appPath)
            },
        )
    }
}
