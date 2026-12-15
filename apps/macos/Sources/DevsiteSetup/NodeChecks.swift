// The checks of the devsite node (ADR 0005), which `doctor` runs first, and of the other machines' nodes as this one reaches them.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps
import Foundation

extension CheckId {
    static let nodeAnswers = CheckId("node-answers")
    static let nodeVersion = CheckId("node-version")
    static let nodeApp = CheckId("node-app")
    static let nodeFirewall = CheckId("node-firewall")
    static let nodeProjects = CheckId("node-projects")
    static let nodeTailnetListener = CheckId("node-tailnet-listener")
    static let otherMachine = CheckId("other-machine")
}

extension Set<CheckId> {
    /// What a start of the devsite node from devsite.app changes.
    static let nodeStart: Set = [.nodeAnswers, .nodeVersion, .nodeApp]
}

extension Context {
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

    /// The program lsof names as listening on a port: its command, and its command with its pid for the detail line.
    private func holderOf(_ port: Int) -> (name: String, command: String)? {
        let lsof = exec("lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"], seconds: TimeLimit.read)
        guard let pid = lsof.out.firstMatch(of: /^p(\d+)$/.anchorsMatchLineEndings())?.1,
              let command = lsof.out.firstMatch(of: /^c(.+)$/.anchorsMatchLineEndings())?.1 else { return nil }
        return ("\(command) (pid \(pid))", String(command))
    }

    /// The other machines reach this node only on its Tailscale IPs; while another program holds the port there, they reach it on a fallback port if one was free, and the node takes the port at its next refresh once it is free.
    func tailnetListenerChecks(_ listeners: [TailnetListener]) -> [Check] {
        let refresh = tailnetRefreshMilliseconds / 1000
        return listeners.map { listener in
            let label = "the devsite node listens for other machines on \(listener.address)"
            guard let error = listener.error else { return .green(.nodeTailnetListener, label) }
            let port = portOf(listener.address)
            let meanwhile = listener.fallback.map { "; the other machines reach the node on \($0) meanwhile" } ?? ""
            guard error == "EADDRINUSE", let holder = holderOf(port) else {
                return .red(
                    .nodeTailnetListener, label,
                    "the listen failed (\(error))\(meanwhile)",
                    fix: """
                    `lsof -nP -iTCP:\(port) -sTCP:LISTEN` names the program that holds the port; stop it, \
                    and the devsite node takes the port within \(refresh) s
                    """,
                )
            }
            return .red(
                .nodeTailnetListener, label,
                "\(holder.name) holds the port\(meanwhile)",
                fix: "stop \(holder.command); the devsite node takes the port within \(refresh) s",
            )
        }
    }
}

/// A string the shell passes as one argument, as it prints in a command to copy.
private func shellArg(_ text: String) -> String {
    "'\(text.replacingOccurrences(of: "'", with: "'\\''"))'"
}

/// A machine whose node is refused or times out runs no devsite, has its node stopped, or sleeps: none is a fault, so it gets no check. peerPort: the peer port every machine shares; an older node names no port for a machine. osFallbackPort: this machine's Tailscale name and the fallback port the OS gave its node, which a machine with another program at its ports cannot be told (#171).
func peerChecks(_ peers: [PeerState], peerPort: Int, osFallbackPort: (machine: String, port: Int)?) -> [Check] {
    peers.compactMap { peerCheck($0, peerPort: peerPort, osFallbackPort: osFallbackPort) }
}

/// The peer port and the fallback ports after it, which every node tries in turn.
private func peerPorts(_ peerPort: Int) -> ClosedRange<Int> {
    peerPort ... fallbackPorts(peerPort).upperBound
}

private func peerCheck(_ peer: PeerState, peerPort: Int, osFallbackPort: (machine: String, port: Int)?) -> Check? {
    let ports = peerPorts(peerPort)
    let range = "\(ports.lowerBound)-\(ports.upperBound)"
    let label = "the devsite node on \(peer.machine) speaks this node's protocol"
    let port = peer.port ?? peerPort
    let answersLabel = "the devsite node on \(peer.machine) answers on port \(port)"
    switch peer.state {
    case .refused, .timeout:
        return nil
    case .sameProtocol:
        return .green(.otherMachine, label, "reached on port \(port)")
    case let .notANode(programOnUpMachine):
        let fix = if let osFallbackPort, programOnUpMachine {
            """
            another program holds ports \(range) on this machine too, \
            so the devsite node listens on port \(osFallbackPort.port): \
            run `bunx devsite init --peer-port \(shellArg("\(osFallbackPort.machine)=\(osFallbackPort.port)"))` \
            on \(peer.machine)
            """
        } else {
            "run `bunx devsite doctor` on \(peer.machine)"
        }
        return .red(.otherMachine, answersLabel, "another program answers there", fix: fix)
    case .blocked:
        let extra = ports.contains(port) ? "" : " and \(port)"
        return .red(
            .otherMachine, answersLabel,
            "\(peer.machine) is up, but no call reaches its node",
            fix: """
            a firewall or a Tailscale access rule blocks the port: run `bunx devsite doctor` on \(peer.machine), \
            which names a macOS firewall block, \
            or allow TCP ports \(range)\(extra) between your machines in Tailscale's access rules
            """,
        )
    case .denied:
        return .red(
            .otherMachine, "the devsite node on \(peer.machine) accepts this machine's calls",
            "its Tailscale names another user for this machine",
            fix: "log in both machines to one Tailscale user",
        )
    case let .otherProtocol(number):
        let theirs = number.map(String.init) ?? "unknown"
        let fix = (number ?? 0) > peerProtocol
            ? "update devsite on this machine: \(initFix)"
            : "update devsite on \(peer.machine)"
        return .red(.otherMachine, label, "it speaks protocol \(theirs), this node \(peerProtocol)", fix: fix)
    }
}

/// The port the OS gave the node on the Tailscale IP the other machines call, which the node tells them, with this machine's Tailscale name; nil while the node listens on the peer port or a fallback port.
func osFallbackPortOf(_ status: Status, peerPort: Int) -> (machine: String, port: Int)? {
    let listeners = status.tailnetListeners ?? []
    func ipOf(_ address: String) -> String {
        let host = address[..<(address.lastIndex(of: ":") ?? address.endIndex)]
        return host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }
    let told = peerIp(of: listeners.map { ipOf($0.address) })
    guard let fallback = listeners.first(where: { ipOf($0.address) == told })?.fallback,
          let machine = status.tailnetName else { return nil }
    let port = portOf(fallback)
    return peerPorts(peerPort).contains(port) ? nil : (machine, port)
}
