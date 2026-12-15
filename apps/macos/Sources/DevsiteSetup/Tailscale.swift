// Tailscale as the setup and `doctor` read it: this machine's Tailscale IP, and the split DNS route that sends the phone's `.internal` lookups to the main machine's dnsmasq. The node writes the route; the setup and `doctor` only read it, and `uninstall` on the last machine asks to delete it.
import DevsiteDaemons
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps
import Foundation

private let splitDnsLabel = "the Tailscale split DNS route for .internal points to a machine whose node answers"
/// why and fix: the detail every check that needs the IP prints, and the fix line of the "Tailscale is up" check.
enum TailscaleIp {
    case absent
    case noIp(why: String, fix: String)
    case ip(String)
}

/// The route names nameservers that are not this machine, each with its device's name when Tailscale lists it.
enum SplitDns {
    case thisMachine
    case noRoute
    case unreadable
    case elsewhere(ips: [String], others: [String])
}

extension CheckId {
    static let tailscaleUp = CheckId("tailscale-up")
    static let splitDnsRoute = CheckId("split-dns-route")
}

extension Context {
    func tailscale(_ args: [String]) -> ProgramResult {
        tailscaleCall(args, env: env, seconds: TimeLimit.read).runNow()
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
    private func tailscaleDnsOff() -> Bool {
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

    /// What the split DNS route says of this machine's own lookups, for the checks of devsite's dnsmasq.
    func internalLookups(_ ip: String, _ peers: [PeerState]) -> InternalLookups {
        let split = readSplitDns(ip)
        let main = if case let .elsewhere(ips, _) = split, ips.count == 1 {
            ips[0]
        } else {
            ip
        }
        return InternalLookups(mainIp: main, answers: routeAnswers(split, peers), dnsOff: tailscaleDnsOff)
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

    private func splitDnsCheck(_ ip: String, _ split: SplitDns, _ peers: [PeerState], secretHeld: Bool) -> Check {
        if case .thisMachine = split {
            return .green(.splitDnsRoute, "\(splitDnsLabel) (this machine, \(ip))")
        }
        if let main = mainMachine(split, peers) {
            return .green(.splitDnsRoute, "\(splitDnsLabel) (\(main.machine), \(main.ip ?? ""))")
        }
        let detail = splitDnsDetail(split)
        if case .unreadable = split {
            return .red(
                .splitDnsRoute, splitDnsLabel, detail,
                fix: "update Tailscale, so `tailscale dns status` lists the split DNS routes",
            )
        }
        guard secretHeld else {
            return .red(
                .splitDnsRoute, splitDnsLabel,
                detail,
                fix: """
                the devsite node writes the route once the login Keychain holds the OAuth client secret: \
                see the check above
                """,
            )
        }
        if case .noRoute = split {
            return .red(
                .splitDnsRoute, splitDnsLabel, detail,
                fix: "the devsite node writes the route within 10 s; its log says why it has not: \(nodeLog)",
            )
        }
        return .red(
            .splitDnsRoute, splitDnsLabel, detail,
            fix: """
            the devsite node takes the route over about 6 s after the machine it names stops answering; \
            its log says why it has not: \(nodeLog)
            """,
        )
    }

    /// A machine with no Tailscale gets none: devsite runs no dnsmasq there. peers: the other machines' nodes, as this machine's node reaches them.
    func tailscaleChecks(_ tailscale: TailscaleIp, _ secretState: SecretState, _ peers: [PeerState]) -> [Check] {
        let upLabel = "Tailscale is up"
        switch tailscale {
        case .absent:
            return []
        case let .noIp(why, fix):
            return [.red(.tailscaleUp, upLabel, why, fix: fix), .skipped(.splitDnsRoute, splitDnsLabel, why)]
        case let .ip(ip):
            let split = readSplitDns(ip)
            let secret = secretCheck(secretState)
            return [
                .green(.tailscaleUp, "\(upLabel), with IP \(ip)"),
                secret,
                splitDnsCheck(ip, split, peers, secretHeld: secret.isGreen),
            ]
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
private func mainMachine(_ split: SplitDns, _ peers: [PeerState]) -> PeerState? {
    guard case let .elsewhere(ips, _) = split, ips.count == 1 else { return nil }
    return peers.first { peer in
        switch peer.state {
        case .sameProtocol, .otherProtocol: peer.ip == ips[0]
        default: false
        }
    }
}

/// The green cases of the split DNS check.
private func routeAnswers(_ split: SplitDns, _ peers: [PeerState]) -> Bool {
    if case .thisMachine = split {
        return true
    }
    return mainMachine(split, peers) != nil
}

// MARK: - For `uninstall`

private let dnsAdminUrl = "https://login.tailscale.com/admin/dns"

/// What uninstall asks or says about the split DNS route; both nil when no route is left. item: the question whether to delete it. note: why devsite leaves it.
struct RouteRemoval {
    var item: SharedItem?
    var note: String?
}

extension Context {
    /// nil with no stored secret: this machine then never wrote the route.
    func planRouteRemoval() async -> RouteRemoval? {
        guard let held = routeSecret() else { return nil }
        let secret: String? = if case let .readBySecurity(text) = held { text } else { nil }
        if case .answered = await readNode(),
           let other = await readPeers().first(where: { $0.state == .sameProtocol })
        {
            return RouteRemoval(note: "\(other.machine)'s node answers, so it takes over the split DNS route.")
        }
        guard let route = await readRoute(secret: secret, env: env) else {
            return RouteRemoval(note: """
            devsite could not read the split DNS route from Tailscale's API, so it leaves the route. On your last \
            machine, delete the internal nameserver in the Tailscale admin console: \(dnsAdminUrl)
            """)
        }
        return RouteRemoval(item: route.isEmpty ? nil : routeItem(route, secret: secret))
    }

    private func routeItem(_ route: [String], secret: String?) -> SharedItem {
        let env = env
        return SharedItem(
            heading: "The split DNS route",
            details: [
                "It sends your phone's .internal lookups to \(route.joined(separator: ", ")).",
                "No other machine's node answers, so no machine takes it over.",
            ],
            question: "Delete the internal split DNS route from your tailnet?",
            defaultYes: true,
            done: "The internal split DNS route is deleted.",
            kept: "The internal split DNS route stays.",
            run: {
                guard await deleteRoute(secret: secret, env: env) else {
                    throw StepFailure("""
                    Tailscale's API did not delete the route. Delete the internal nameserver in the Tailscale \
                    admin console: \(dnsAdminUrl)
                    """)
                }
            },
        )
    }
}
