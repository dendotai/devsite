// The other machines' devsite nodes (ADR 0005): the checks that they reach this one and this one reaches them, and the port `--peer-port` saves for one.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps
import Foundation

extension CheckId {
    static let nodeTailnetListener = CheckId("node-tailnet-listener")
    static let otherMachine = CheckId("other-machine")
}

extension Context {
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
        guard portText.wholeMatch(of: /\d+/) != nil, let number = Int(portText), isPort(number) else {
            return .failure(StopError("\(usage); \(portText.isEmpty ? "nothing" : portText) is not a port (1-65535)"))
        }
        return .success(PeerPort(machine: String(value[..<equals]), port: number))
    }
}

extension Context {
    /// The port of --peer-port, which the node saves at once when it answers; the port still to save once the steps start the node, or nil.
    func peerToSaveLater(_ peer: PeerPort?, dryRun: Bool) async throws -> PeerPort? {
        guard let peer else { return nil }
        let nodeRuns = await readNode().isAnswered
        if dryRun {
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

    func saveAndReport(_ peer: PeerPort?) async throws {
        guard let peer else { return }
        if let why = await savePeerPort(peer, check: false) {
            throw StopError("\(why); nothing changed.")
        }
        write("Saved port \(peer.port) for \(peer.machine): this machine's node calls it there.\n")
    }
}
