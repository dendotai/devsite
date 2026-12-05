// Tailscale as the setup and `doctor` read it: this machine's Tailscale IP, and the split DNS route that sends the phone's `.internal` lookups to the main machine's dnsmasq. The node writes the route; the setup and `doctor` only read it.
import DevsiteNode
import Foundation

private let splitDnsDomain = "internal"
private let splitDnsLabel = "the Tailscale split DNS route for .internal points to a machine whose node answers"
private let secretLabel = """
the login Keychain holds the Tailscale OAuth client secret, so the devsite node can write the split DNS route
"""

let secretItem = "login Keychain, service devsite, account tailscale-oauth-client-secret"
/// The comment devsite.app's node gives the item it stores (apps/macos/Sources/DevsiteNode/Keychain.swift); an item with no such comment was stored before #180, through `security`, which it trusts.
private let secretComment = "Only devsite.app reads this secret with no prompt."

/// why and fix: the detail every check that needs the IP prints, and the fix line of the "Tailscale is up" check.
enum TailscaleIp {
    case absent
    case noIp(why: String, fix: String)
    case ip(String)
}

/// missing: the Keychain holds no secret. anyProgram: it holds one stored before #180, which any program reads with no prompt. devsiteApp: it holds one only devsite.app reads with no prompt.
enum SecretState {
    case missing
    case anyProgram
    case devsiteApp
}

/// The route names nameservers that are not this machine, each with its device's name when Tailscale lists it.
enum SplitDns {
    case thisMachine
    case noRoute
    case unreadable
    case elsewhere(ips: [String], others: [String])
}

extension Context {
    /// The Tailscale apps from the Mac App Store and Tailscale's site put no `tailscale` on PATH; their CLI sits inside the app. TAILSCALE_BE_CLI=1 makes that CLI act as the CLI with no terminal.
    func tailscale(_ args: [String]) -> CommandResult {
        let onPath = exec("tailscale", args, extraEnv: ["TAILSCALE_BE_CLI": "1"])
        guard onPath.missing else { return onPath }
        let appCli = systemPath("Applications", "Tailscale.app", "Contents", "MacOS", "Tailscale")
        return exec(appCli, args, extraEnv: ["TAILSCALE_BE_CLI": "1"])
    }

    /// A Tailscale switched off with `tailscale down` still reports its IP (`tailscale ip -4` too), so only BackendState "Running" counts as an IP in use.
    func tailscaleIp() -> TailscaleIp {
        let status = tailscale(["status", "--json"])
        guard !status.missing else { return .absent }
        let down = TailscaleIp.noIp(why: "Tailscale is down (no IP)", fix: "start Tailscale and log in")
        guard let json = try? JSONSerialization.jsonObject(with: Data(status.out.utf8)) as? [String: Any] else {
            return down
        }
        let backend = json["BackendState"] as? String
        if backend == "Stopped" {
            return .noIp(
                why: "Tailscale is switched off", fix: "switch Tailscale on in its menu, or run `tailscale up`",
            )
        }
        if backend == "NeedsLogin" || backend == "NeedsMachineAuth" {
            return .noIp(why: "Tailscale needs a login", fix: "log in to Tailscale")
        }
        let ips = ((json["Self"] as? [String: Any])?["TailscaleIPs"] as? [Any])?.compactMap { $0 as? String } ?? []
        guard backend == "Running", let ip = ips.first(where: isIpv4) else { return down }
        return .ip(ip)
    }

    /// The `'Use Tailscale DNS' status` section of `tailscale dns status`: with it off (`--accept-dns=false`), this machine sends no lookup through the split DNS routes. A Tailscale that prints no such section counts as on.
    func tailscaleDnsOff() -> Bool {
        let dns = tailscale(["dns", "status"])
        return dns.status == 0
            && dns.out.split(separator: "\n")
            .contains { $0.trimmingCharacters(in: .whitespaces) == "Tailscale DNS: disabled." }
    }

    /// The nameservers of the `internal` route, or nil when `tailscale dns status` gives no answer. Its section reads `Split DNS Routes:`, then one `  - <domain> -> <nameserver>` line per nameserver; Tailscale marks the format as preliminary.
    private func splitDnsNameservers() -> [String]? {
        let dns = tailscale(["dns", "status"])
        guard dns.status == 0 else { return nil }
        let lines = dns.out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "Split DNS Routes:" })
        else {
            return []
        }
        var out: [String] = []
        for line in lines[(start + 1)...] {
            guard let match = line.wholeMatch(of: /\s*-\s+(\S+)\s+->\s+(\S+)\s*/) else {
                if line.trimmingCharacters(in: .whitespaces).isEmpty || line.first?.isWhitespace == false {
                    break
                }
                continue
            }
            var domain = String(match.1).lowercased()
            if domain.hasSuffix(".") {
                domain.removeLast()
            }
            if domain == splitDnsDomain {
                out.append(String(match.2))
            }
        }
        return out
    }

    /// `tailscale status` lists one device per line: its Tailscale IP, then its name.
    private func deviceName(_ ip: String) -> String? {
        let status = tailscale(["status"])
        guard status.status == 0 else { return nil }
        for line in status.out.split(separator: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.count > 1, words[0] == ip {
                return String(words[1])
            }
        }
        return nil
    }

    func readSplitDns(_ ip: String) -> SplitDns {
        guard let nameservers = splitDnsNameservers() else { return .unreadable }
        if nameservers.isEmpty {
            return .noRoute
        }
        let others = nameservers.filter { $0 != ip }
        if others.isEmpty {
            return .thisMachine
        }
        return .elsewhere(ips: others, others: others.map { nameserver in
            deviceName(nameserver).map { "\(nameserver), the Tailscale IP of \($0)" }
                ?? "\(nameserver), another device's Tailscale IP"
        })
    }

    /// `security` with no -w prints the item's attributes and never the password, so this check keeps the secret out of the output and shows no prompt.
    func secretState() -> SecretState {
        let found = exec(
            "security", ["find-generic-password", "-s", "devsite", "-a", "tailscale-oauth-client-secret"],
        )
        guard found.status == 0 else { return .missing }
        return found.out.contains("\"icmt\"<blob>=\"\(secretComment)\"") ? .devsiteApp : .anyProgram
    }

    private func secretCheck() -> Check {
        switch secretState() {
        case .devsiteApp:
            .green(secretLabel)
        case .anyProgram:
            .red(
                secretLabel,
                "stored the old way: the node cannot read it, and any program can",
                fix: """
                run `bunx devsite init`. It stores the secret again, \
                so only devsite.app reads it with no prompt.
                """,
                repair: .limitSecret,
            )
        case .missing:
            .red(
                secretLabel,
                "no secret",
                fix: """
                run `bunx devsite init`. \
                It asks for a Tailscale OAuth client secret and tells you where to create one.
                """,
                repair: .tailscaleSecret,
            )
        }
    }

    private func splitDnsCheck(_ ip: String, _ split: SplitDns, _ peers: [PeerStatus], secretHeld: Bool) -> Check {
        if case .thisMachine = split {
            return .green("\(splitDnsLabel) (this machine, \(ip))")
        }
        if let main = mainMachine(split, peers) {
            return .green("\(splitDnsLabel) (\(main.machine), \(main.ip ?? ""))")
        }
        let detail = splitDnsDetail(split)
        if case .unreadable = split {
            return .red(
                splitDnsLabel, detail, fix: "update Tailscale, so `tailscale dns status` lists the split DNS routes",
            )
        }
        guard secretHeld else {
            return .red(
                splitDnsLabel,
                detail,
                fix: """
                the devsite node writes the route once the login Keychain holds the OAuth client secret: \
                see the check above
                """,
            )
        }
        if case .noRoute = split {
            return .red(
                splitDnsLabel, detail,
                fix: "the devsite node writes the route within 10 s; its log says why it has not: \(nodeLog)",
            )
        }
        return .red(
            splitDnsLabel, detail,
            fix: """
            the devsite node takes the route over about 6 s after the machine it names stops answering; \
            its log says why it has not: \(nodeLog)
            """,
        )
    }

    /// A machine with no Tailscale gets none: devsite runs no dnsmasq there. peers: the other machines' nodes, as this machine's node reaches them.
    func tailscaleChecks(_ tailscale: TailscaleIp, _ peers: [PeerStatus]) -> [Check] {
        let upLabel = "Tailscale is up"
        switch tailscale {
        case .absent:
            return []
        case let .noIp(why, fix):
            return [.red(upLabel, why, fix: fix), .skipped(splitDnsLabel, why)]
        case let .ip(ip):
            let split = readSplitDns(ip)
            let secret = secretCheck()
            let held = if case .green = secret.state {
                true
            } else {
                false
            }
            return [.green("\(upLabel), with IP \(ip)"), secret, splitDnsCheck(ip, split, peers, secretHeld: held)]
        }
    }
}

/// What `tailscale dns status` shows, for a route that is not this machine's alone.
private func splitDnsDetail(_ split: SplitDns) -> String {
    switch split {
    case .thisMachine, .noRoute: "no route"
    case .unreadable: "`tailscale dns status` gave no answer"
    case let .elsewhere(_, others): "it points to \(others.joined(separator: "; "))"
    }
}

/// The other machine the route names, when its node answers on any protocol: that machine is the main machine, and its node relays to every other machine (#66).
private func mainMachine(_ split: SplitDns, _ peers: [PeerStatus]) -> PeerStatus? {
    guard case let .elsewhere(ips, _) = split, ips.count == 1 else { return nil }
    return peers.first { $0.ip == ips[0] && [.sameProtocol, .otherProtocol].contains($0.state) }
}

/// The green cases of the split DNS check.
func routeAnswers(_ split: SplitDns, _ peers: [PeerStatus]) -> Bool {
    if case .thisMachine = split {
        return true
    }
    return mainMachine(split, peers) != nil
}
