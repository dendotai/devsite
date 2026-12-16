// The node's part of the tailnet (#66): this machine's Tailscale IPs and user, the other machines, and the user and the IPs of a device that calls.
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers

package struct Peer: Sendable, Equatable {
    package let machine: String
    package let ip: String

    package init(machine: String, ip: String) {
        self.machine = machine
        self.ip = ip
    }
}

/// name: this machine's Tailscale device name. machines: every other machine of this user; peers: those Tailscale lists as online.
package struct Tailnet: Sendable {
    package let ips: [String]
    package let name: String
    package let user: Int
    package let machines: [Peer]
    package let peers: [Peer]

    /// The one Tailscale IP that other nodes call and key this machine by.
    package var selfIp: String? {
        peerIp(of: ips)
    }

    package init(ips: [String], name: String, user: Int, machines: [Peer], peers: [Peer]) {
        self.ips = ips
        self.name = name
        self.user = user
        self.machines = machines
        self.peers = peers
    }
}

/// How long the node keeps the owner of an IP: during a page's burst one run of `tailscale whois` took 1.24 s, and the other node waits 2.5 s for its whole answer (#269). A Tailscale IP stays with its device.
private let whoisSeconds = 60.0

/// What this machine's Tailscale tells the node, and the last reading of it.
package final class TailnetReader: Sendable {
    private let tailscale: any Tailscale
    private let clock: any NodeClock
    private let lastRead = NIOLockedValueBox<Tailnet?>(nil)
    private let whoisKept = NIOLockedValueBox<[String: (who: (user: Int, ips: [String]), until: Date)]>([:])

    package init(tailscale: any Tailscale, clock: any NodeClock) {
        self.tailscale = tailscale
        self.clock = clock
    }

    /// The tailnet as the last `refresh` read it; nil before the first one, and while Tailscale is not running.
    package var last: Tailnet? {
        lastRead.withLockedValue { $0 }
    }

    /// Reads the tailnet and keeps it as `last`.
    @discardableResult
    package func refresh() async -> Tailnet? {
        let net = await read()
        lastRead.withLockedValue { $0 = net }
        return net
    }

    package func read() async -> Tailnet? {
        await tailscale.tailnet()
    }

    /// The Tailscale user who owns a tailnet IP, and every IP of that device; nil for an address outside the tailnet.
    package func whois(_ ip: String) async -> (user: Int, ips: [String])? {
        if let kept = whoisKept.withLockedValue({ $0[ip] }), kept.until > clock.now {
            return kept.who
        }
        guard let who = await tailscale.whois(ip) else { return nil }
        whoisKept.withLockedValue { $0[ip] = (who, clock.now.addingTimeInterval(whoisSeconds)) }
        return who
    }
}
