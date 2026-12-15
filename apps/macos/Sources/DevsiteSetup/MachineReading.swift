// The one reading of this machine: `doctor`, the setup, the launch from Finder, and the start after an update take its checks, so they never disagree. The checks of the other machines and of the repo stay in `doctor`.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps

/// Caddy's install with the storage devsite found for it.
enum FoundCaddy {
    case unknown(why: String)
    case known(KnownInstall, Storage)
}

/// Who prints the checks: a fix line the setup prints never sends the user back to the setup.
enum ChecksPrinter {
    case doctor
    case setup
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
    let dns: DnsmasqProbe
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
    func findCaddyAndStorage(_ settings: Settings) async -> FoundCaddy {
        switch findCaddy(settings) {
        case let .unknown(why): .unknown(why: why)
        case let .known(install): await .known(install, findStorage(install))
        }
    }

    func readMachine(_ settings: Settings, for printer: ChecksPrinter) async -> MachineReading {
        await readMachine(settings, findCaddyAndStorage(settings), for: printer)
    }

    func readMachine(_ settings: Settings, _ caddy: FoundCaddy, for printer: ChecksPrinter) async -> MachineReading {
        let node = await readNode()
        var nodeSection = nodeChecks(node)
        var peers: [PeerState] = []
        if case let .answered(status) = node {
            nodeSection += tailnetListenerChecks(status.tailnetListeners ?? [])
            peers = await readPeers()
        }
        let secret = secretState()
        let dns = probeDnsmasq(settings, peers)
        var caddySection = await caddySectionChecks(caddy, node, settings, for: printer)
        let caddyUp = caddySection.contains { $0.id == .caddyAdmin && !$0.isRed }
        caddySection += tailnetHttpsChecks(node, dns.tailscale, caddyUp: caddyUp, for: printer)
        let sections = [
            CheckSection(heading: "Caddy", checks: caddySection),
            CheckSection(heading: "Tailscale", checks: tailscaleChecks(dns.tailscale, secret, peers)),
            CheckSection(heading: "dnsmasq", checks: dns.checks),
        ]
        return MachineReading(
            node: node, caddy: caddy, peers: peers, secret: secret, dns: dns,
            nodeSection: CheckSection(heading: "devsite node (\(nodeAddress))", checks: nodeSection),
            sections: sections.filter { !$0.checks.isEmpty },
        )
    }

    private func caddySectionChecks(
        _ caddy: FoundCaddy, _ node: NodeAnswer, _ settings: Settings, for printer: ChecksPrinter,
    ) async -> [Check] {
        switch caddy {
        case let .unknown(why):
            return [.red(.caddyKnown, "devsite knows this machine's Caddy install", why, fix: unknownFix())]
        case let .known(install, storage):
            let printedJsonFix = switch printer {
            case .doctor: jsonFix
            case .setup: jsonFixInSetup
            }
            return await caddyChecks(
                install, storage, cert: certTarget(node), runManual: settings.caddyRunManual,
                loadFix: setupPrintsJson(install, settings) ? printedJsonFix : nil,
            )
        }
    }
}
