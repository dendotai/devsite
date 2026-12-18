// Which machine is the main machine (#110): the one the `internal` split DNS route names. Its node writes the route; every other node follows it over one open connection that carries a heartbeat each interval, and takes over when the main machine says it is going or misses 3 heartbeats.
import DevsiteMachine
import DevsiteNodeApi
import DevsitePeers
import Foundation
import NIOCore
import NIOHTTP1

/// The seconds between two heartbeats.
let heartbeat = 2.0
let missedHeartbeats = 3.0
/// How often a node that knows the route reads it again, in heartbeat intervals: another machine may have written it, and nothing then tells this one. An old main machine still sends heartbeats to a node that follows it.
private let recheckBeats = 15.0
/// A sleep that macOS cancels may send no wake, so the node reads the route again after this long.
private let sleepSeconds = 60.0
package let heartbeatLine = "heartbeat\n"
let goingLine = "going\n"

/// The Tailscale device name decides which machine takes over: the first in this order. Two machines can have one name; then the IP decides, in an order every node computes alike.
private func byName(_ first: Peer, _ second: Peer) -> Bool {
    let (one, two) = (first.machine.lowercased(), second.machine.lowercased())
    return one != two ? one < two : first.ip > second.ip
}

/// The `internal` split DNS route, as one secret reads and writes it.
package protocol SplitDnsRoute: Sendable {
    /// The IPs the route names, none for no route; nil when Tailscale's API gave no answer.
    func read() async -> [String]?
    func write(_ ip: String) async -> Bool
}

extension SplitDnsApi: SplitDnsRoute {}

/// What the main machine's part takes from this machine and from Tailscale's API.
package struct MainMachineSources: Sendable {
    /// The OAuth client secret in the login Keychain; nil for none.
    let secret: @Sendable () async -> String?
    let route: @Sendable (_ secret: String) -> any SplitDnsRoute
    /// Whether this machine, at its Tailscale IP, serves `.internal` names.
    let servesNames: @Sendable (_ ip: String, _ loop: any EventLoop) async -> Bool

    package init(
        secret: @escaping @Sendable () async -> String?, route: @escaping @Sendable (String) -> any SplitDnsRoute,
        servesNames: @escaping @Sendable (String, any EventLoop) async -> Bool,
    ) {
        self.secret = secret
        self.route = route
        self.servesNames = servesNames
    }

    /// The Keychain, Tailscale's API, and the dnsmasq and Caddy of this machine.
    package static func thisMac(_ env: [String: String]) -> Self {
        Self(
            secret: { await readSecret(env: env) }, route: { SplitDnsApi(secret: $0, env: env) },
            servesNames: { await servesInternalNames($0, on: $1, env: env) },
        )
    }
}

package actor MainMachine {
    private let sources: MainMachineSources
    private let tailnet: TailnetReader
    let caller: PeerCaller
    let clock: any NodeClock
    private var state = RouteState.unknown(why: "the route is not read yet")
    private var secret: String?
    private var api: (any SplitDnsRoute)?
    /// Whether Tailscale's API answered this node's last call.
    private var apiAnswered = true
    /// Only one read or write of the route runs at a time.
    private(set) var busy: Task<Void, Never>?
    /// A read of the route that found no main machine waits until then before the next one.
    private var nextSettle = Date.distantPast
    private var nextRecheck = Date.distantPast
    private var sleepingUntil = Date.distantPast
    private var stopped = false
    /// The other nodes' connections for heartbeats.
    var followers: [ObjectIdentifier: Channel] = [:]
    var follow: Follow?
    private(set) var lastBeat: Date
    private var timer: Task<Void, Never>?

    package init(sources: MainMachineSources, tailnet: TailnetReader, caller: PeerCaller, clock: any NodeClock) {
        self.sources = sources
        self.tailnet = tailnet
        self.caller = caller
        self.clock = clock
        lastBeat = clock.now
    }

    package func start() {
        lastBeat = clock.now
        timer = Task {
            await clock.every(heartbeat) { await self.beat() }
        }
    }

    package var current: RouteState {
        state
    }

    private func set(_ next: RouteState) {
        guard next != state else { return }
        state = next
        switch next {
        case let .main(ip): logError("this machine is the main machine: the split DNS route names \(ip)")
        case let .follower(machine, ip): logError("the main machine is \(machine) (\(ip))")
        case let .unknown(why): logError("the main machine is unknown: \(why)")
        case .noSecret: break
        }
    }

    func stopFollowing() {
        follow?.conn?.close(promise: nil)
        follow?.pending?.close(promise: nil)
        follow = nil
    }

    private func loadApi() async -> (any SplitDnsRoute)? {
        let read = await sources.secret()
        if read != secret {
            secret = read
            api = read.map(sources.route)
            apiAnswered = true
        }
        return api
    }

    private func readRoute(_ api: any SplitDnsRoute) async -> [String]? {
        let route = await api.read()
        apiAnswered = route != nil
        return route
    }

    /// Runs the work, unless other work on the route runs already.
    private func exclusive(_ work: @escaping @Sendable (isolated MainMachine) async -> Void) {
        if busy == nil {
            afterRunning(work)
        }
    }

    /// Runs the work once the work that runs now ended. `busy` holds it from this call on, so no refresh starts other work between the two.
    @discardableResult
    private func afterRunning(_ work: @escaping @Sendable (isolated MainMachine) async -> Void) -> Task<Void, Never> {
        let running = busy
        let task = Task {
            await running?.value
            await work(self)
        }
        busy = task
        Task {
            await task.value
            if busy == task {
                busy = nil
            }
        }
        return task
    }

    /// This machine sleeps, or its node stops: it reads and writes no route.
    private var isAway: Bool {
        stopped || clock.now < sleepingUntil
    }

    private var isUnknown: Bool {
        if case .unknown = state {
            return true
        }
        return false
    }

    private func settle() async {
        guard let net = tailnet.last else { return set(.unknown(why: "Tailscale is not running")) }
        guard let loaded = await loadApi() else {
            stopFollowing()
            return set(.noSecret)
        }
        guard let route = await readRoute(loaded) else {
            return set(.unknown(why: "Tailscale's API gave no answer"))
        }
        applyRoute(route, net)
        if isUnknown {
            await elect(gone: nil, seen: route, net)
        }
    }

    private func recheck() async {
        // Set before the read: a follower that leaves during it sets it back, so one more read follows.
        nextRecheck = clock.now.addingTimeInterval(recheckBeats * heartbeat)
        let route: [String]? = if let api {
            await readRoute(api)
        } else {
            nil
        }
        if let net = tailnet.last, let route {
            return applyRoute(route, net)
        }
        // A read that failed runs again at the next tailnet refresh.
        nextRecheck = .distantPast
    }

    /// A route that names a device Tailscale does not list as a machine of this user is followed like a machine: it counts as gone only after missed heartbeats, never by Tailscale's online flag.
    private func applyRoute(_ route: [String], _ net: Tailnet) {
        if let ip = net.selfIp, route.contains(ip) {
            stopFollowing()
            return set(.main(ip: ip))
        }
        guard let named = route.first else {
            stopFollowing()
            return set(.unknown(why: "the split DNS route names no machine"))
        }
        let peer = net.machines.first { route.contains($0.ip) } ?? Peer(machine: named, ip: named)
        if follow?.peer.ip != peer.ip {
            stopFollowing()
            follow = Follow(peer: peer, route: route, at: clock.now)
            connect()
        }
        set(.follower(machine: peer.machine, ip: peer.ip))
    }

    /// The other machines whose node can write the route, the one that went left out.
    private func writers(of net: Tailnet, gone: Peer?) async -> [Peer] {
        let asker = caller
        return await withTaskGroup(of: Peer?.self) { group in
            for peer in net.machines where peer.ip != gone?.ip {
                group.addTask {
                    let answer = await asker.ask(peer, "/hello")
                    return answer.read(Hello.self)?.routeWriter == true ? peer : nil
                }
            }
            var writers: [Peer] = []
            for await peer in group {
                if let peer {
                    writers.append(peer)
                }
            }
            return writers
        }
    }

    /// gone: the main machine that went, left out of the vote. seen: the route as this node last read it.
    private func elect(gone: Peer?, seen: [String], _ net: Tailnet) async {
        let ip = net.selfIp
        var voters = await writers(of: net, gone: gone)
        let serves = if let ip {
            await sources.servesNames(ip, caller.loop)
        } else {
            false
        }
        if api != nil, let ip, serves {
            voters.append(Peer(machine: net.name, ip: ip))
        }
        let first = voters.sorted(by: byName).first
        guard let first, let ip, first.ip == ip, let api else {
            nextSettle = clock.now.addingTimeInterval(2 * heartbeat)
            return set(.unknown(why: first.map { "\($0.machine) takes over the split DNS route" } ?? (serves
                    ? "no machine's node can write the split DNS route"
                    :
                    "this machine does not serve .internal names yet, "
                    + "and no other machine can take over the split DNS route")))
        }
        guard let now = await readRoute(api) else { return set(.unknown(why: "Tailscale's API gave no answer")) }
        if now.sorted() != seen.sorted() {
            return applyRoute(now, net)
        }
        // This machine went to sleep during the vote: a machine that sleeps serves nothing.
        if isAway {
            return
        }
        guard await api.write(ip) else {
            apiAnswered = false
            nextSettle = clock.now.addingTimeInterval(2 * heartbeat)
            return set(.unknown(why: "Tailscale's API did not take the new route"))
        }
        logError("wrote \(ip) into the split DNS route for .internal")
        stopFollowing()
        set(.main(ip: ip))
    }

    func takeOver(_ why: String) {
        guard let follow else { return }
        let (peer, route) = (follow.peer, follow.route)
        logError("\(peer.machine) \(why): a takeover of the split DNS route starts")
        stopFollowing()
        set(.unknown(why: "\(peer.machine) \(why)"))
        guard let net = tailnet.last else { return }
        // A read that still runs may have started before the main machine went, so the vote follows it.
        afterRunning { node in
            if case .main = node.state {
                return
            }
            await node.elect(gone: peer, seen: route, net)
        }
    }

    private func beat() {
        let now = clock.now
        // A gap of 2 intervals is shorter than the 3 missed heartbeats after which another machine takes over, so this node reads the route before it could act on a stale one.
        let asleep = now.timeIntervalSince(lastBeat) > 2 * heartbeat
        lastBeat = now
        for channel in followers.values {
            channel.writeAndFlush(
                HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(string: heartbeatLine))),
                promise: nil,
            )
        }
        // This machine slept, or its process was stopped: what it knew of the route may be stale, so it reads the route first.
        if asleep, state != .noSecret {
            stopFollowing()
            set(.unknown(why: "this machine woke"))
            nextSettle = .distantPast
            sleepingUntil = .distantPast
            return
        }
        guard let followed = follow else { return }
        if now.timeIntervalSince(followed.lastHeartbeat) > missedHeartbeats * heartbeat {
            Task { await self.takeOverIfGone() }
            return
        }
        connect()
    }
}

package extension MainMachine {
    /// Each tailnet refresh calls it; it reads the route when this node does not know it, and again from time to time.
    func tick() {
        guard busy == nil, !isAway else { return }
        switch state {
        case .main, .follower:
            if clock.now >= nextRecheck {
                exclusive { await $0.recheck() }
            }
        default:
            if clock.now >= nextSettle {
                exclusive { await $0.settle() }
            }
        }
    }

    /// Reads the secret and the route again now, whatever the state, for `init` once it stored the secret.
    func settleNow() async -> RouteState {
        await afterRunning { await $0.settle() }.value
        return state
    }

    /// Whether this node can take the route, for another node's vote: it holds a secret that Tailscale's API did not just refuse, and its machine serves `.internal` names and does not go to sleep. A node that just started reads the Keychain first, so it answers right.
    func canWrite() async -> Bool {
        guard !isAway, let ip = tailnet.last?.selfIp else { return false }
        if api == nil, await loadApi() == nil {
            return false
        }
        guard apiAnswered else { return false }
        return await sources.servesNames(ip, caller.loop)
    }

    /// Another node's open connection for heartbeats; its answer head and first heartbeat are written.
    /// The add and the remove of one connection run in two tasks with no order: a connection that closed first is never added.
    func addFollower(_ channel: Channel) {
        guard channel.isActive else { return }
        followers[ObjectIdentifier(channel)] = channel
    }

    /// A node that stops following may have taken the route over while this machine's network was gone, so the main machine reads the route again.
    func removeFollower(_ channel: Channel) {
        followers[ObjectIdentifier(channel)] = nil
        guard !isAway, case .main = state else { return }
        nextRecheck = .distantPast
        exclusive { await $0.recheck() }
    }

    /// This machine goes to sleep: tells every node that follows this one, and reads no route until the wake.
    func sleep() async {
        sleepingUntil = clock.now.addingTimeInterval(sleepSeconds)
        stopFollowing()
        set(.unknown(why: "this machine goes to sleep"))
        await sendGoing()
    }

    func wake() {
        sleepingUntil = .distantPast
        nextSettle = .distantPast
        // A read that is still running may have started before the sleep.
        afterRunning { await $0.settle() }
    }

    /// This node stops: it tells every node that follows it, and from then on reads and writes no route.
    func close() async {
        timer?.cancel()
        stopped = true
        stopFollowing()
        await sendGoing()
    }
}
