// Which machine is the main machine (#110): the one the `internal` split DNS route names. Its node writes the route; every other node follows it over one open connection that carries a heartbeat each interval, and takes over when the main machine says it is going or misses 3 heartbeats.
import Foundation
import NIOCore
import NIOHTTP1

let missedHeartbeats = 3.0
/// How often a node that knows the route reads it again, in heartbeat intervals: another machine may have written it, and nothing then tells this one. An old main machine still sends heartbeats to a node that follows it.
private let recheckBeats = 15.0
/// A sleep that macOS cancels may send no wake, so the node reads the route again after this long.
private let sleepSeconds = 60.0
let heartbeatLine = "heartbeat\n"
let goingLine = "going\n"

/// noSecret: the login Keychain holds no OAuth client secret. unknown: the route is not read yet, or Tailscale's API gave no answer; why says which.
enum RouteState: Encodable, Equatable, Sendable {
    case main(ip: String)
    case follower(machine: String, ip: String)
    case noSecret
    case unknown(why: String)

    private enum Keys: String, CodingKey {
        case role, ip, machine, why
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .main(ip):
            try fields.encode("main", forKey: .role)
            try fields.encode(ip, forKey: .ip)
        case let .follower(machine, ip):
            try fields.encode("follower", forKey: .role)
            try fields.encode(machine, forKey: .machine)
            try fields.encode(ip, forKey: .ip)
        case .noSecret:
            try fields.encode("no-secret", forKey: .role)
        case let .unknown(why):
            try fields.encode("unknown", forKey: .role)
            try fields.encode(why, forKey: .why)
        }
    }
}

/// The Tailscale device name decides which machine takes over: the first in this order. Two machines can have one name; then the IP decides, in an order every node computes alike.
private func byName(_ first: Peer, _ second: Peer) -> Bool {
    let (one, two) = (first.machine.lowercased(), second.machine.lowercased())
    return one != two ? one < two : first.ip > second.ip
}

actor MainMachine {
    let env: [String: String]
    private let tailnet: @Sendable () -> Tailnet?
    let caller: PeerCaller
    let heartbeat: Double
    private var state = RouteState.unknown(why: "the route is not read yet")
    private var secret: String?
    private var api: SplitDnsApi?
    /// Whether Tailscale's API answered this node's last call.
    private var apiAnswered = true
    /// Only one read or write of the route runs at a time.
    private var busy: Task<Void, Never>?
    /// A read of the route that found no main machine waits until then before the next one.
    private var nextSettle = Date.distantPast
    private var nextRecheck = Date.distantPast
    private var sleepingUntil = Date.distantPast
    /// The other nodes' connections for heartbeats.
    var followers: [ObjectIdentifier: Channel] = [:]
    var follow: Follow?
    private var lastTimer = Date()
    private var timer: Task<Void, Never>?

    init(env: [String: String], tailnet: @escaping @Sendable () -> Tailnet?, caller: PeerCaller) {
        self.env = env
        self.tailnet = tailnet
        self.caller = caller
        // DEVSITE_HEARTBEAT_MS shortens the interval in tests.
        heartbeat = (env["DEVSITE_HEARTBEAT_MS"].flatMap(Double.init) ?? 2000) / 1000
    }

    func start() {
        lastTimer = Date()
        timer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(self.heartbeat))
                self.beat()
            }
        }
    }

    var current: RouteState {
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

    private func loadApi() async -> SplitDnsApi? {
        let read = await readSecret(env: env)
        if read != secret {
            secret = read
            api = read.map { SplitDnsApi(secret: $0, env: env) }
            apiAnswered = true
        }
        return api
    }

    private func readRoute(_ api: SplitDnsApi) async -> [String]? {
        let route = await api.read()
        apiAnswered = route != nil
        return route
    }

    @discardableResult
    private func exclusive(_ work: @escaping @Sendable (isolated MainMachine) async -> Void) -> Task<Void, Never> {
        if let busy {
            return busy
        }
        let task = Task {
            await work(self)
            self.busy = nil
        }
        busy = task
        return task
    }

    private var isUnknown: Bool {
        if case .unknown = state {
            return true
        }
        return false
    }

    private func settle() async {
        guard let net = tailnet() else { return set(.unknown(why: "Tailscale is not running")) }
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
        nextRecheck = Date().addingTimeInterval(recheckBeats * heartbeat)
        let route: [String]? = if let api {
            await readRoute(api)
        } else {
            nil
        }
        if let net = tailnet(), let route {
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
            follow = Follow(peer: peer, route: route)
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
                    return answer.json?["routeWriter"] as? Bool == true ? peer : nil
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
            await servesNames(ip, on: caller.loop, env: env)
        } else {
            false
        }
        if api != nil, let ip, serves {
            voters.append(Peer(machine: net.name, ip: ip))
        }
        let first = voters.sorted(by: byName).first
        guard let first, let ip, first.ip == ip, let api else {
            nextSettle = Date().addingTimeInterval(2 * heartbeat)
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
        if Date() < sleepingUntil {
            return
        }
        guard await api.write(ip) else {
            apiAnswered = false
            nextSettle = Date().addingTimeInterval(2 * heartbeat)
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
        guard let net = tailnet() else { return }
        // A read that still runs may have started before the main machine went, so the vote follows it.
        let running = busy
        Task {
            await running?.value
            if case .main = self.state {
                return
            }
            self.exclusive { await $0.elect(gone: peer, seen: route, net) }
        }
    }

    private func beat() {
        let now = Date()
        // A gap of 2 intervals is shorter than the 3 missed heartbeats after which another machine takes over, so this node reads the route before it could act on a stale one.
        let asleep = now.timeIntervalSince(lastTimer) > 2 * heartbeat
        lastTimer = now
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

extension MainMachine {
    /// Each tailnet refresh calls it; it reads the route when this node does not know it, and again from time to time.
    func tick() {
        guard busy == nil, Date() >= sleepingUntil else { return }
        switch state {
        case .main, .follower:
            if Date() >= nextRecheck {
                exclusive { await $0.recheck() }
            }
        default:
            if Date() >= nextSettle {
                exclusive { await $0.settle() }
            }
        }
    }

    /// Reads the secret and the route again now, whatever the state, for `init` once it stored the secret.
    func settleNow() async -> RouteState {
        await busy?.value
        nextSettle = .distantPast
        await exclusive { await $0.settle() }.value
        return state
    }

    /// Whether this node can take the route, for another node's vote: it holds a secret that Tailscale's API did not just refuse, and its machine serves `.internal` names and does not go to sleep. A node that just started reads the Keychain first, so it answers right.
    func canWrite() async -> Bool {
        guard Date() >= sleepingUntil, let ip = tailnet()?.selfIp else { return false }
        if api == nil, await loadApi() == nil {
            return false
        }
        guard apiAnswered else { return false }
        return await servesNames(ip, on: caller.loop, env: env)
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
        guard case .main = state else { return }
        nextRecheck = .distantPast
        exclusive { await $0.recheck() }
    }

    /// Tells every node that follows this one that it is going, waiting at most half a second for each.
    /// This machine goes to sleep: tells every node that follows this one, and reads no route until the wake.
    func sleep() async {
        sleepingUntil = Date().addingTimeInterval(sleepSeconds)
        stopFollowing()
        set(.unknown(why: "this machine goes to sleep"))
        await sendGoing()
    }

    func wake() {
        sleepingUntil = .distantPast
        nextSettle = .distantPast
        // A read that is still running may have started before the sleep.
        let running = busy
        Task {
            await running?.value
            self.exclusive { await $0.settle() }
        }
    }

    func close() async {
        timer?.cancel()
        stopFollowing()
        await sendGoing()
    }
}
