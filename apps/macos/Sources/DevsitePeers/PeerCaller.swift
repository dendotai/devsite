// The calls from this node to the other machines' nodes, and the port each one listens on.
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// The ports the state file keeps for the calls between machines, read from any thread. DevsiteProjects holds the file, and this module does not import it, so the node joins the two. A change returns once it is on disk.
package protocol SavedPeerPorts: Sendable {
    /// Peer IP → the port its node told this one.
    var peerPorts: [String: Int] { get }
    /// The port the OS last gave this node while the peer port and the fallback ports were taken.
    var fallbackPort: Int? { get }
    func changePeerPorts(_ change: @escaping @Sendable (inout [String: Int]) -> Void) async throws
    func saveFallbackPort(_ port: Int) async throws
}

/// Calls to the other nodes: at the port the peer's node told, then at the peer port; after a refusal or another program's answer there, at the fallback ports, all at once.
package final class PeerCaller: Sendable {
    private let loops: any EventLoopGroup
    /// The port every node listens on for the others.
    let peerPort: Int
    private let saved: any SavedPeerPorts
    private let tailscale: any Tailscale
    private let connections: PeerConnections
    /// Peer IP → the fallback port its node answered on.
    private let found = NIOLockedValueBox<[String: Int]>([:])

    package init(
        loops: any EventLoopGroup, peerPort: Int, saved: any SavedPeerPorts, tailscale: any Tailscale,
        clock: any NodeClock,
    ) {
        self.loops = loops
        self.peerPort = peerPort
        self.saved = saved
        self.tailscale = tailscale
        connections = PeerConnections(tailscale: tailscale, clock: clock)
    }

    /// Another one for each call, so a slow machine's calls never hold up the others'.
    package var loop: any EventLoop {
        loops.next()
    }

    package func ask(_ peer: Peer, _ path: String) async -> PeerAnswer {
        await ask(peer, path, body: nil)
    }

    func ask(_ peer: Peer, _ path: String, body: Data?) async -> PeerAnswer {
        if let told = saved.peerPorts[peer.ip] {
            let answer = await ask(ip: peer.ip, port: told, path, body: body)
            if !answer.nodeMayBeElsewhere {
                return answer
            }
            // The node may have told another port during the call.
            try? await saved.changePeerPorts { ports in
                if ports[peer.ip] == told {
                    ports[peer.ip] = nil
                }
            }
        }
        if let known = found.withLockedValue({ $0[peer.ip] }) {
            let answer = await ask(ip: peer.ip, port: known, path, body: body)
            if !answer.nodeMayBeElsewhere {
                return answer
            }
            found.withLockedValue { $0[peer.ip] = nil }
        }
        let first = await ask(ip: peer.ip, port: peerPort, path, body: body)
        if !first.nodeMayBeElsewhere {
            return first
        }
        let tries = await withTaskGroup(of: (Int, PeerAnswer).self) { group in
            for port in fallbackPorts(peerPort) {
                group.addTask { await (port, self.ask(ip: peer.ip, port: port, path, body: body)) }
            }
            return await group.reduce(into: []) { $0.append($1) }.sorted { $0.0 < $1.0 }
        }
        guard let hit = tries.first(where: { $0.1.fromNode }) else { return first }
        found.withLockedValue { $0[peer.ip] = hit.0 }
        return hit.1
    }

    /// A call to one port alone.
    func ask(ip: String, port: Int, _ path: String, body: Data?) async -> PeerAnswer {
        await connections.ask(on: loop, ip: ip, port: port, path: path, body: body)
    }

    /// The port the peer's node told, else the fallback port it last answered on, else the peer port.
    package func portOf(_ peer: Peer) -> Int {
        saved.peerPorts[peer.ip] ?? found.withLockedValue { $0[peer.ip] } ?? peerPort
    }

    /// Opens a connection to the peer's node, at the port `portOf` gives.
    package func connect(
        to peer: Peer, within seconds: Double, setUp: @escaping ChannelSetUp,
    ) -> EventLoopFuture<any Channel> {
        tailscale.connect(to: peer.ip, port: portOf(peer), within: seconds, on: loop, setUp: setUp)
    }

    /// A port another machine's node listens on, by that machine's IP; that machine's peer port deletes the saved one. Returns once it is on disk.
    package func keepPort(_ port: Int, of ip: String) async throws {
        let kept: Int? = port == peerPort ? nil : port
        try await saved.changePeerPorts { $0[ip] = kept }
    }
}

/// Why a node gave no answer (#126). blocked: its machine is up, but no call reaches the node (a firewall or a Tailscale access rule). hung: its machine accepts the connection, and the node sends nothing. gone: its machine sleeps, is off, or left the network.
package enum Silence {
    case blocked
    case hung
    case gone
}

package extension PeerCaller {
    /// A call to a peer's node, with the ping and the connection that tell why it gave no answer, at once, so a machine that sleeps costs one wait.
    func reach(_ peer: Peer, _ path: String) async -> (answer: PeerAnswer, silence: Silence?) {
        async let answer = ask(peer, path)
        async let opened = takesConnection(peer)
        async let pong = tailscale.pongs(peer.ip)
        let (got, open, isUp) = await (answer, opened, pong)
        switch got {
        case .timeout:
            return (got, open ? .hung : isUp ? .blocked : .gone)
        case .notANode:
            return (got, isUp ? .blocked : .gone)
        default:
            return (got, nil)
        }
    }

    /// What each machine's node answers now, for `GET /peers`, in the order of the machines.
    func states(of peers: [Peer]) async -> [PeerState] {
        await withTaskGroup(of: (Int, PeerState).self) { group in
            for (index, peer) in peers.enumerated() {
                group.addTask { await (index, self.state(of: peer)) }
            }
            return await group.reduce(into: []) { $0.append($1) }.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// A hung node's machine still accepts the connection, while a Tailscale access rule drops it.
    private func takesConnection(_ peer: Peer) async -> Bool {
        let channel = try? await connect(to: peer, within: peerSeconds) { $0.eventLoop.makeSucceededVoidFuture() }.get()
        try? await channel?.close()
        return channel != nil
    }

    private func state(of peer: Peer) async -> PeerState {
        let (answer, silence) = await reach(peer, "/hello")
        // An HTTP answer comes from another program, never from a firewall, which closes the connection.
        let program = if case .notANode(http: true) = answer {
            true
        } else {
            false
        }
        let state: PeerState.State = if silence == .blocked {
            program ? .notANode(programOnUpMachine: true) : .blocked
        } else {
            switch answer {
            case let .otherProtocol(number): .otherProtocol(number)
            case .answer: .sameProtocol
            case .denied: .denied
            case .refused: .refused
            case .timeout: .timeout
            case .notANode: .notANode(programOnUpMachine: false)
            }
        }
        return PeerState(machine: peer.machine, ip: peer.ip, port: portOf(peer), state: state)
    }
}
