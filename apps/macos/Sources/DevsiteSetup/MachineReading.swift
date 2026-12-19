// The one reading of this machine: `doctor`, the setup, the launch from Finder, and the start after an update take its checks, so they never disagree. The checks of the other machines and of the repo stay in `doctor`.
import DevsiteCaddy
import DevsiteDaemons
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps

/// With no Tailscale IP, devsite runs no dnsmasq: a machine with no Tailscale gets no checks, a stopped Tailscale one skipped check.
struct DnsReading {
    let tailscale: TailscaleIp
    let dnsmasq: Dnsmasq?
    let checks: [Check]
}

struct CheckSection {
    let heading: String
    let checks: [Check]
}

/// secret: how the login Keychain holds the Tailscale OAuth client secret. sections: Caddy, Tailscale, and dnsmasq, each only when it has checks.
struct MachineReading {
    let node: NodeAnswer
    let caddy: FoundCaddy
    let peers: [PeerState]
    let secret: SecretState
    let dns: DnsReading
    let nodeSection: CheckSection
    let sections: [CheckSection]

    var checks: [Check] {
        ([nodeSection] + sections).flatMap(\.checks)
    }

    /// The program the node runs on, for the firewall step.
    var nodeRuntime: String? {
        if case let .answered(status) = node {
            return status.runtime
        }
        return nil
    }
}

extension Context {
    /// peers: the other machines' nodes, as this machine's node reaches them.
    private func readDns(_ settings: Settings, _ peers: [PeerState]) -> DnsReading {
        let tailscale = tailscaleIp()
        switch tailscale {
        case .absent:
            return DnsReading(tailscale: tailscale, dnsmasq: nil, checks: [])
        case let .noIp(why, _):
            let skipped = Check.skipped(.dnsmasqAnswer, "dnsmasq on the Tailscale IP answers .internal with it", why)
            return DnsReading(tailscale: tailscale, dnsmasq: nil, checks: [skipped])
        case let .ip(ip):
            let (dnsmasq, checks) = readDnsmasq(
                ip: ip, runManual: settings.dnsmasqRunManual, internalLookups(ip, peers),
            )
            return DnsReading(tailscale: tailscale, dnsmasq: dnsmasq, checks: checks)
        }
    }

    func describe(_ dns: DnsReading) -> String {
        if let dnsmasq = dns.dnsmasq {
            return describe(dnsmasq)
        }
        if case let .noIp(why, _) = dns.tailscale {
            return "none, \(why)"
        }
        return "none, Tailscale is not on this machine"
    }

    func readMachine(_ settings: Settings, for printer: ChecksPrinter) async -> MachineReading {
        await readMachine(settings, findCaddyAndStorage(settings), for: printer)
    }

    func readMachine(_ settings: Settings, _ caddy: FoundCaddy, for printer: ChecksPrinter) async -> MachineReading {
        await readMachine(settings, caddy, for: printer) { _ in }
    }

    /// nodeRead: gets the node's checks at once, as the checks after them can wait seconds for another machine or for Caddy.
    func readMachine(
        _ settings: Settings, _ caddy: FoundCaddy, for printer: ChecksPrinter, nodeRead: (CheckSection) -> Void,
    ) async -> MachineReading {
        let node = await readNode()
        var listeners: [Check] = []
        if case let .answered(status) = node {
            listeners = tailnetListenerChecks(status.tailnetListeners ?? [])
        }
        let nodeSection = CheckSection(heading: "devsite node (\(nodeAddress))", checks: nodeChecks(node) + listeners)
        nodeRead(nodeSection)
        let peers = node.isAnswered ? await readPeers() : []
        let secret = secretState(readBy: node)
        let dns = readDns(settings, peers)
        var caddySection = await caddyChecks(
            caddy, settings, cert: certTarget(node),
            firewallWatcher: caddy.homebrewPrefix.map { [caddyFirewallWatcherCheck(prefix: $0)] } ?? [], for: printer,
        )
        let caddyUp = caddySection.contains { $0.id == .caddyAdmin && !$0.isRed }
        caddySection += tailnetHttpsChecks(node, dns.tailscale, caddyUp: caddyUp, for: printer)
        let sections = [
            CheckSection(heading: "Caddy", checks: caddySection),
            CheckSection(heading: "Tailscale", checks: tailscaleChecks(dns.tailscale, secret, peers)),
            CheckSection(heading: "dnsmasq", checks: dns.checks),
        ]
        return MachineReading(
            node: node, caddy: caddy, peers: peers, secret: secret, dns: dns,
            nodeSection: nodeSection,
            sections: sections.filter { !$0.checks.isEmpty },
        )
    }
}
