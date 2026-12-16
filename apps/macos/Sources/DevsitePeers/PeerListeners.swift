// The listeners for the other machines' nodes (#66) on this machine's Tailscale IPs, at the peer port or a fallback port, and the port this machine tells the others.
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// A listener for the other nodes on one Tailscale IP, and the connections it took, which a stop closes too.
private final class PeerListener: Sendable {
    let channel: Channel
    let port: Int
    let children: NIOLockedValueBox<[ObjectIdentifier: Channel]>

    init(channel: Channel, port: Int, children: NIOLockedValueBox<[ObjectIdentifier: Channel]>) {
        self.channel = channel
        self.port = port
        self.children = children
    }

    func stop() {
        channel.close(promise: nil)
        for child in children.withLockedValue({ Array($0.values) }) {
            child.close(promise: nil)
        }
    }
}

private func errorCode(_ error: Error) -> String {
    switch (error as? IOError)?.errnoCode {
    case EADDRINUSE: "EADDRINUSE"
    case EADDRNOTAVAIL: "EADDRNOTAVAIL"
    case EACCES: "EACCES"
    case EPERM: "EPERM"
    case EINVAL: "EINVAL"
    default: "error"
    }
}

package final class PeerListeners: Sendable {
    private struct State {
        /// The listener on each Tailscale IP.
        var held: [String: PeerListener] = [:]
        /// A bind that fails is logged once per IP, as each refresh tries it again; the code stays for `GET /status`.
        var failed: [String: String] = [:]
        /// Whether another machine may hold a port other than the peer port for this node: true at the start, as an earlier run may have told one.
        var away = true
    }

    private let env: [String: String]
    private let loops: any EventLoopGroup
    private let caller: PeerCaller
    private let saved: any SavedPeerPorts
    private let answers: @Sendable () -> any ChannelHandler
    private let state = NIOLockedValueBox(State())

    /// answers: the handler of one connection, which reads the calls and writes the node's answers.
    package init(
        env: [String: String], loops: any EventLoopGroup, caller: PeerCaller, saved: any SavedPeerPorts,
        answers: @escaping @Sendable () -> any ChannelHandler,
    ) {
        self.env = env
        self.loops = loops
        self.caller = caller
        self.saved = saved
        self.answers = answers
    }

    private func bind(_ ip: String, _ port: Int) async throws -> PeerListener {
        let address = try SocketAddress(ipAddress: ip, port: port)
        let children = NIOLockedValueBox<[ObjectIdentifier: Channel]>([:])
        let channel = try await ServerBootstrap(group: loops)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [answers] channel in
                children.withLockedValue { $0[ObjectIdentifier(channel)] = channel }
                channel.closeFuture.whenComplete { _ in
                    children.withLockedValue { $0[ObjectIdentifier(channel)] = nil }
                }
                return channel.eventLoop.makeCompletedFuture {
                    let ops = channel.pipeline.syncOperations
                    try ops.addHandler(HTTPResponseEncoder())
                    try ops.addHandler(ByteToMessageHandler(HTTPRequestDecoder()))
                    try ops.addHandler(HTTPServerProtocolErrorHandler())
                    try ops.addHandler(answers())
                }
            }
            .bind(to: address).get()
        return PeerListener(channel: channel, port: channel.localAddress?.port ?? port, children: children)
    }

    /// Listens on each Tailscale IP of this machine, at the peer port, or at a fallback port while another program holds it; Tailscale can start after the node or give it a new IP. One call at a time.
    package func listen(on ips: [String]) async {
        let peerPort = caller.peerPort
        let gone = state.withLockedValue { state in
            state.failed = state.failed.filter { ips.contains($0.key) }
            let gone = state.held.filter { !ips.contains($0.key) }
            state.held = state.held.filter { ips.contains($0.key) }
            return gone
        }
        for listener in gone.values {
            listener.stop()
        }
        for ip in ips {
            let held = state.withLockedValue { $0.held[ip] }
            if held?.port == peerPort {
                continue
            }
            do {
                let listener = try await bind(ip, peerPort)
                // The fallback port takes no new call; the heartbeat connections on it stay, so the nodes that follow this one miss no heartbeat.
                held?.channel.close(promise: nil)
                state.withLockedValue { state in
                    state.held[ip] = listener
                    state.failed[ip] = nil
                }
                continue
            } catch {
                let first = state.withLockedValue { $0.failed.updateValue(errorCode(error), forKey: ip) == nil }
                if first {
                    logError("cannot listen on \(addressOf(ip, peerPort)): \(error)")
                }
            }
            if held == nil {
                await listenOnFallback(ip)
            }
        }
    }

    private func listenOnFallback(_ ip: String) async {
        let fromOs = saved.fallbackPort.map { [$0, 0] } ?? [0]
        for port in Array(fallbackPorts(caller.peerPort)) + fromOs {
            guard let listener = try? await bind(ip, port) else { continue }
            state.withLockedValue { $0.held[ip] = listener }
            let bound = listener.port
            if fromOs.contains(port) {
                try? await saved.saveFallbackPort(bound)
            }
            logError("the other machines reach this node on \(addressOf(ip, bound))")
            return
        }
    }

    /// Tells the other machines the port this node listens on. Every refresh while the node is away from the peer port, as a machine that was off or asleep missed the last one; once back, one call with the peer port, which no refresh waits on.
    package func tellPort(to tailnet: Tailnet) async {
        guard let ip = tailnet.selfIp, let port = state.withLockedValue({ $0.held[ip]?.port }) else { return }
        let isAway = port != caller.peerPort
        let wasAway = state.withLockedValue { state in
            defer { state.away = isAway }
            return state.away
        }
        if isAway {
            await send(port, to: tailnet.peers)
        } else if wasAway {
            Task { await self.send(port, to: tailnet.peers) }
        }
    }

    private func send(_ port: Int, to peers: [Peer]) async {
        let body = Data(#"{"port":\#(port)}"#.utf8)
        await withTaskGroup(of: Void.self) { [caller] group in
            for peer in peers {
                group.addTask { _ = await caller.ask(peer, "/port", body: body) }
            }
        }
    }

    /// Each Tailscale IP with the peer port, why the node cannot listen there, and where it listens in its place, for `GET /status`.
    package func addresses(on ips: [String]) -> [TailnetListener] {
        let now = state.withLockedValue { $0 }
        return ips.map { ip in
            let error = now.failed[ip]
            let fallback = error == nil ? nil : now.held[ip].map { addressOf(ip, $0.port) }
            return TailnetListener(address: addressOf(ip, caller.peerPort), error: error, fallback: fallback)
        }
    }

    /// Whether a call to this node's own Tailscale IP gets its answer; nil with no listener at the peer port. The macOS firewall closes every call to a program it blocks, from this machine too, except on loopback (#126).
    package func answerCalls(on ips: [String]) async -> Bool? {
        let ip: String
        let port: Int
        if let selfAt = env.devsite.selfAt {
            (ip, port) = selfAt
        } else {
            let failed = state.withLockedValue { $0.failed }
            guard let found = ips.first(where: { failed[$0] == nil }) else { return nil }
            ip = found
            port = caller.peerPort
        }
        return await caller.ask(ip: ip, port: port, "/hello", body: nil).fromNode
    }
}
