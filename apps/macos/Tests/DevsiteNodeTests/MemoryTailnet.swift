// One tailnet in memory for every machine of a test. A connection between two machines is a real one on 127.0.0.1, at a port the OS gives, so a test needs no IP of its own per machine; the tailnet holds its bytes while one of the two machines is out of reach.
import DevsiteNodeApi
@testable import DevsitePeers
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// The Tailscale user of every machine.
private let user = 1001
private let anotherUser = 2002

/// How a machine answers the others.
enum Reach: Sendable {
    case inReach
    /// Its node's process is stopped: macOS still takes connections for it, and nothing answers.
    case hung
    /// It drops every packet: it sleeps, is off, or left the network.
    case gone
    /// Its node ended: every connection of it is closed, and nothing listens.
    case ended
    /// Its firewall accepts each connection and closes it with no answer.
    case blocked

    /// The network brings each call an answer, or an end.
    var answers: Bool {
        self == .inReach || self == .blocked
    }
}

final class MemoryTailnet: Sendable {
    private struct Machine {
        let peer: Peer
        var reach = Reach.inReach
        var online = true
    }

    private struct State {
        var machines: [Machine] = []
        /// Address on the tailnet → the port on 127.0.0.1 that stands for it.
        var ports: [String: Int] = [:]
        /// A caller's port on 127.0.0.1 → its Tailscale IP.
        var callers: [Int: String] = [:]
        /// The IPs whose devices answer `tailscale ping` though their node does not.
        var pongs: Set<String> = []
        /// The IPs whose owner Tailscale names as another user.
        var foreign: Set<String> = []
        /// The addresses where a machine drops each connect, though it is in reach.
        var silent: Set<String> = []
        /// The IPs each machine asked the owner of, by that machine's IP.
        var whois: [String: [String]] = [:]
        var links: [Link] = []
        /// How many connects of each machine wait for an answer of 127.0.0.1.
        var opening: [String: Int] = [:]
        /// The seconds each connect of a machine waits that no machine answers.
        var dropped: [String: [Double]] = [:]

        func reach(of ip: String) -> Reach {
            machines.first { $0.peer.ip == ip }?.reach ?? .gone
        }
    }

    private let state = NIOLockedValueBox(State())
    /// What a blocked machine's firewall does with each connection.
    private let firewall: any Channel
    /// Each read of the tailnet waits here.
    let reads = Gate()

    init() throws {
        firewall = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.close() }
            .bind(host: "127.0.0.1", port: 0).wait()
    }

    deinit {
        firewall.close(promise: nil)
    }

    func add(_ peer: Peer, online: Bool) {
        state.withLockedValue { $0.machines.append(Machine(peer: peer, online: online)) }
    }

    func tailscale(of machine: Peer, clock: MachineClock) -> MemoryTailscale {
        MemoryTailscale(machine: machine, clock: clock, net: self)
    }

    // MARK: - What a test does to a machine

    func set(_ reach: Reach, of ip: String) {
        let links = state.withLockedValue { state in
            for index in state.machines.indices where state.machines[index].peer.ip == ip {
                state.machines[index].reach = reach
            }
            if reach == .ended {
                state.ports = state.ports.filter { !$0.key.hasPrefix("\(ip):") }
            }
            return state.links.filter { $0.ends.contains(ip) }
        }
        for link in links {
            if reach == .ended {
                link.close()
            } else {
                link.changed()
            }
        }
    }

    func answersPing(_ ip: String) {
        state.withLockedValue { _ = $0.pongs.insert(ip) }
    }

    /// Tailscale names another user as the owner of the machine, so the others take no call from it.
    func giveToAnotherUser(_ ip: String) {
        state.withLockedValue { _ = $0.foreign.insert(ip) }
    }

    /// The address takes no connection and refuses none, as a port a firewall drops.
    func silence(_ ip: String, port: Int) {
        state.withLockedValue { _ = $0.silent.insert(addressOf(ip, port)) }
    }

    /// Cuts every open connection of the machine once.
    func cut(_ ip: String) {
        for link in state.withLockedValue({ state in state.links.filter { $0.ends.contains(ip) } }) {
            link.close()
        }
    }

    /// Another program listens at the address: the one at the port of 127.0.0.1.
    func occupy(_ ip: String, port: Int, by program: Int) {
        state.withLockedValue { $0.ports[addressOf(ip, port)] = program }
    }

    func free(_ ip: String, port: Int) {
        state.withLockedValue { $0.ports[addressOf(ip, port)] = nil }
    }

    /// Whether something listens at the address.
    func listens(_ ip: String, port: Int) -> Bool {
        state.withLockedValue { $0.ports[addressOf(ip, port)] != nil }
    }

    /// The IPs the machine asked Tailscale the owner of, in order.
    func whoisCalls(of ip: String) -> [String] {
        state.withLockedValue { $0.whois[ip] ?? [] }
    }

    // MARK: - What a test waits for

    /// A connect to the machine ends with no help of the clock.
    func answers(_ ip: String) -> Bool {
        state.withLockedValue { $0.reach(of: ip).answers }
    }

    /// The machine drops every packet, so each connect to it waits until its time is over.
    func drops(_ ip: String) -> Bool {
        state.withLockedValue { $0.reach(of: ip) == .gone }
    }

    /// A call of the machine is on its way to a machine that answers.
    func hasCall(from ip: String) -> Bool {
        state.withLockedValue { state in
            state.opening[ip, default: 0] > 0
                || state.links
                .contains { $0.caller == ip && $0.waits && state.reach(of: $0.target).answers }
        }
    }

    /// The calls of the machine to one that gives no answer. dropped: the seconds each connect waits; unanswered: how many calls went out on an open connection.
    func lostCalls(from ip: String) -> (dropped: [Double], unanswered: Int) {
        state.withLockedValue { state in
            (
                state.dropped[ip] ?? [],
                state.links.count { $0.caller == ip && $0.waits && !state.reach(of: $0.target).answers },
            )
        }
    }

    // MARK: - For one machine

    fileprivate func tailnet(of own: Peer) -> Tailnet {
        let others = state.withLockedValue { $0.machines }.filter { $0.peer != own }
        return Tailnet(
            ips: [own.ip], name: own.machine, user: user, machines: others.map(\.peer),
            peers: others.filter(\.online).map(\.peer),
        )
    }

    fileprivate func owner(of ip: String, for asker: String) -> (user: Int, ips: [String])? {
        state.withLockedValue { state in
            state.whois[asker, default: []].append(ip)
            guard state.machines.contains(where: { $0.peer.ip == ip }) else { return nil }
            return (state.foreign.contains(ip) ? anotherUser : user, [ip])
        }
    }

    fileprivate func pongs(_ ip: String) -> Bool {
        state.withLockedValue { $0.pongs.contains(ip) }
    }

    fileprivate func callerIp(port: Int?) -> String {
        state.withLockedValue { state in port.flatMap { state.callers[$0] } ?? "" }
    }

    /// Whether bytes pass between the two machines now.
    func joins(_ ends: [String]) -> Bool {
        state.withLockedValue { state in
            ends.allSatisfy { state.reach(of: $0).answers }
        }
    }

    fileprivate enum Way {
        /// The port on 127.0.0.1 that takes the connection.
        case open(Int)
        case refused
        case dropped
    }

    fileprivate func way(from caller: String, to ip: String, port: Int) -> Way {
        state.withLockedValue { state in
            guard state.reach(of: caller).answers, !state.silent.contains(addressOf(ip, port)) else { return .dropped }
            switch state.reach(of: ip) {
            case .gone: return .dropped
            case .ended: return .refused
            case .blocked where caller != ip: return .open(firewall.localAddress?.port ?? 0)
            default: return state.ports[addressOf(ip, port)].map { .open($0) } ?? .refused
            }
        }
    }

    /// A connect whose packets get no answer: it fails once its time is over.
    fileprivate func drop(
        from caller: String, within seconds: Double, clock: MachineClock, on loop: any EventLoop,
    ) -> EventLoopFuture<any Channel> {
        state.withLockedValue { $0.dropped[caller, default: []].append(seconds) }
        let promise = loop.makePromise(of: (any Channel).self)
        Task {
            try? await clock.sleep(seconds)
            state.withLockedValue { state in
                if let index = state.dropped[caller]?.firstIndex(of: seconds) {
                    state.dropped[caller]?.remove(at: index)
                }
            }
            promise.fail(ChannelError.connectTimeout(.milliseconds(Int64(seconds * 1000))))
        }
        return promise.futureResult
    }

    fileprivate func open(
        _ link: Link, at real: Int, on loop: any EventLoop, setUp: @escaping ChannelSetUp,
    ) -> EventLoopFuture<any Channel> {
        let isBlocked = state.withLockedValue { state in
            state.opening[link.caller, default: 0] += 1
            return link.caller != link.target && state.reach(of: link.target) == .blocked
        }
        let opened = ClientBootstrap(group: loop)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(link) }
                    .flatMap { setUp(channel) }
            }
            .connect(host: "127.0.0.1", port: real)
            // A firewall can close the connection before the caller hears that it opened, and here it always does.
            .flatMap { channel in
                isBlocked ? channel.closeFuture.map { channel } : loop.makeSucceededFuture(channel)
            }
        // The caller writes only once this future ends, so the other machine can always name who calls.
        opened.whenComplete { result in
            self.state.withLockedValue { state in
                state.opening[link.caller, default: 0] -= 1
                if case let .success(channel) = result {
                    state.callers[channel.localAddress?.port ?? 0] = link.caller
                    state.links.append(link)
                }
            }
        }
        opened.whenSuccess { channel in
            channel.closeFuture.whenComplete { _ in
                self.state.withLockedValue { $0.links.removeAll { $0 === link } }
            }
        }
        return opened
    }

    fileprivate func listen(
        on ip: String, port: Int, loops: any EventLoopGroup, setUp: @escaping ChannelSetUp,
    ) async throws -> (channel: any Channel, port: Int) {
        guard state.withLockedValue({ $0.ports[addressOf(ip, port)] == nil }) else {
            throw IOError(errnoCode: EADDRINUSE, reason: "bind")
        }
        let channel = try await ServerBootstrap(group: loops)
            .childChannelInitializer(setUp)
            .bind(host: "127.0.0.1", port: 0).get()
        let real = channel.localAddress?.port ?? 0
        // The OS gives a port when a node asks for 0.
        let given = port == 0 ? real : port
        let address = addressOf(ip, given)
        state.withLockedValue { $0.ports[address] = real }
        channel.closeFuture.whenComplete { _ in
            self.state.withLockedValue { state in
                if state.ports[address] == real {
                    state.ports[address] = nil
                }
            }
        }
        return (channel, given)
    }
}

// The protocol's calls are async, as the real ones run programs.
// swiftlint:disable async_without_await

/// The tailnet as one machine's Tailscale shows it.
struct MemoryTailscale: Tailscale {
    let machine: Peer
    let clock: MachineClock
    let net: MemoryTailnet

    func tailnet() async -> Tailnet? {
        await net.reads.pass()
        return net.tailnet(of: machine)
    }

    func whois(_ ip: String) async -> (user: Int, ips: [String])? {
        net.owner(of: ip, for: machine.ip)
    }

    func pongs(_ ip: String) async -> Bool {
        net.pongs(ip)
    }

    func connect(
        to ip: String, port: Int, within seconds: Double, on _: any EventLoop, setUp: @escaping ChannelSetUp,
    ) -> EventLoopFuture<any Channel> {
        // A loop that runs until the process ends, not the node's: a call that starts as the node stops would otherwise meet a loop that has shut down, where NIO ends the process ("leaking promise").
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        switch net.way(from: machine.ip, to: ip, port: port) {
        case .refused:
            return loop.makeFailedFuture(IOError(errnoCode: ECONNREFUSED, reason: "connect"))
        case .dropped:
            return net.drop(from: machine.ip, within: seconds, clock: clock, on: loop)
        case let .open(real):
            let link = Link(caller: machine.ip, target: ip, net: net)
            return net.open(link, at: real, on: loop, setUp: setUp)
        }
    }

    func listen(
        on ip: String, port: Int, loops: any EventLoopGroup, setUp: @escaping ChannelSetUp,
    ) async throws -> (channel: any Channel, port: Int) {
        try await net.listen(on: ip, port: port, loops: loops, setUp: setUp)
    }

    func callerIp(of address: SocketAddress?) -> String {
        net.callerIp(port: address?.port)
    }
}

// swiftlint:enable async_without_await
