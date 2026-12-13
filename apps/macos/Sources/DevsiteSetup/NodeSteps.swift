// The setup's steps for the devsite node (ADR 0005, ADR 0007): devsite.app registers the node as its own login item, the macOS firewall lets other machines reach it, and the node as devsite 2.0 installed it goes.
import Foundation

/// devsite 2.0 ran a copy of the CLI in Application Support, started by this LaunchAgent.
private let launchAgentLabel = "ai.den.devsite.node"

private let nodeWaitSeconds = 5.0

extension Context {
    var launchAgentPlist: String {
        "\(home)/Library/LaunchAgents/\(launchAgentLabel).plist"
    }

    var launchAgentProgramDir: String {
        "\(supportDir)/node"
    }

    /// DEVSITE_NODE_WAIT_MS shortens the wait in tests.
    private var nodeWait: Double {
        env["DEVSITE_NODE_WAIT_MS"].flatMap(Double.init).map { $0 / 1000 } ?? nodeWaitSeconds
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
        _ = exec("open", ["-W", "-a", appPath, "--args"] + args)
    }

    /// launchctl and the app's launcher stop a node by SIGTERM, which closes it and tells each follower it is going, so a follower starts a takeover (ADR 0005). A node that still answers after both is no node devsite started. Then devsite 2.0's LaunchAgent goes. rerun: the command the user runs again once they stop that node.
    func stopNode(rerun: String) async throws {
        _ = exec("launchctl", ["bootout", "gui/\(userId)/\(launchAgentLabel)"])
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
    func nodeSteps(_ repairs: Set<Repair>, runtime: String?) -> [Step] {
        var steps: [Step] = []
        if repairs.contains(.node) {
            steps.append(Step(
                text: "start the devsite node at login, as you", repair: .node, action: .run(startNodeAtLogin),
            ))
        }
        if repairs.contains(.unblockNode), let runtime {
            // --unblockapp changes an entry and adds none; the firewall keys an entry on the resolved path (#252).
            let resolved = resolvedPath(runtime)
            let add = firewallList().contains { $0.path == resolved } ? [] :
                [RootCommand([socketfilterfw, "--add", runtime])]
            steps.append(Step(
                text: "let other machines reach the devsite node through the macOS firewall",
                repair: .unblockNode,
                action: .root(add + [RootCommand([socketfilterfw, "--unblockapp", runtime])]),
            ))
        }
        return steps
    }

    /// The node saves the port in its state file, as for a port that machine's node tells (#171); nil once saved, else why it was not. check: the node only answers whether it would save it.
    func savePeerPort(_ peer: PeerPort, check: Bool) async -> String? {
        let body: [String: Any] = ["machine": peer.machine, "port": peer.port, "check": check]
        // The node reads `tailscale status` for the machine's IP, which can take 3 s.
        guard let answer = await httpPost("\(nodeUrl)/peer-ports", json: body, seconds: 6) else {
            return "the devsite node does not answer on \(nodeAddress)"
        }
        if answer.succeeded {
            return nil
        }
        let error = (answer.json() as? [String: Any])?["error"] as? String
        return error ?? "the devsite node answered HTTP \(answer.status)"
    }

    /// Earlier runs of `init` left their temp files behind, and a crash still can. A running pid is another run, which deletes its own.
    func removeDeadRunsTempFiles() {
        let dir = tempDir
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        for name in names {
            guard let match = name.wholeMatch(of: /devsite\.next\.(\d+)\.\d+/), let pid = Int32(match.1) else {
                continue
            }
            // Signal 0 tests a pid without signalling it: ESRCH means no process holds it; EPERM means one does, as another user.
            if kill(pid, 0) != 0, errno == ESRCH {
                try? FileManager.default.removeItem(atPath: (dir as NSString).appendingPathComponent(name))
            }
        }
    }
}

/// 0.3 for 300 ms, 5 for 5000 ms.
func formatSeconds(_ seconds: Double) -> String {
    seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
}

/// `--peer-port <machine>=<port>`: the port that machine's node listens on.
struct PeerPort {
    let machine: String
    let port: Int

    /// The machine's name may hold any character, so the port follows the last =.
    static func parse(_ value: String) -> Result<PeerPort, StopError> {
        let usage = "--peer-port takes <machine>=<port>, as `--peer-port 'Mac mini=52011'`"
        guard let equals = value.lastIndex(of: "=")
        else { return .failure(StopError("\(usage); \(value) names no port")) }
        guard equals != value.startIndex else { return .failure(StopError("\(usage); \(value) names no machine")) }
        let portText = String(value[value.index(after: equals)...])
        guard portText.wholeMatch(of: /\d+/) != nil, let number = Int(portText), (1 ... 65535).contains(number) else {
            return .failure(StopError("\(usage); \(portText.isEmpty ? "nothing" : portText) is not a port (1-65535)"))
        }
        return .success(PeerPort(machine: String(value[..<equals]), port: number))
    }
}
