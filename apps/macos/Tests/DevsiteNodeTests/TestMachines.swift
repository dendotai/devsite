// Whole devsite nodes of several machines in one process, on one tailnet in memory (MemoryTailnet) and one clock that only the test moves (MemoryClock). A test moves the clock with `pass`, which stops at each moment a node waits for and lets the nodes finish their work there, so no heartbeat comes late because the machine is busy.
import DevsiteMachine
@testable import DevsiteMainMachine
@testable import DevsiteNode
import DevsiteNodeApi
@testable import DevsitePeers
import Foundation
import NIOConcurrencyHelpers
import Testing

/// The time after which a node reads its tailnet again, and tries a taken port again.
let tailnetRefreshSeconds = Double(tailnetRefreshMilliseconds) / 1000

// In the order of a takeover.
let iMac = Peer(machine: "iMac", ip: "100.64.0.3")
let macMini = Peer(machine: "Mac mini", ip: "100.64.0.2")
let macBook = Peer(machine: "MacBook Pro", ip: "100.64.0.1")

/// What a test sets on a machine before its node starts.
struct MachineSetUp {
    /// What the login Keychain holds.
    var secret: String? = secretOfTailnet
    var servesNames = true
    var home = ScratchHome()
    /// What the node's environment holds on top.
    var env: [String: String] = [:]
    var makeUpdater: MakeUpdater?

    /// A machine whose node reads and writes no split DNS route, for a test of anything else.
    static var withNoSecret: MachineSetUp {
        MachineSetUp(secret: nil)
    }
}

/// One machine and its node.
final class TestMachine: Sendable {
    let peer: Peer
    let node: Node
    let sleepEvents = MemorySleepEvents()
    /// What the login Keychain holds.
    let secret: NIOLockedValueBox<String?>
    /// false once the node stopped, or its process hangs.
    fileprivate let runs = NIOLockedValueBox(true)
    let home: ScratchHome

    fileprivate init(_ peer: Peer, _ setUp: MachineSetUp, on machines: TestMachines) throws {
        self.peer = peer
        let keychain = NIOLockedValueBox(setUp.secret)
        secret = keychain
        home = setUp.home
        // Homebrew in a directory that does not exist, so the node repairs nothing of this machine's.
        let env = ["DEVSITE_USER_HOME": home.path, "DEVSITE_BREW_PREFIX": "\(home.path)/brew"]
            .merging(setUp.env) { $1 }
        let servesNames = setUp.servesNames
        let clock = machines.clock.clock(of: peer.ip)
        let dns = machines.dns
        let sources = NodeSources(
            tailscale: machines.tailnet.tailscale(of: peer, clock: clock),
            mainMachine: MainMachineSources(
                secret: { keychain.withLockedValue { $0 } }, route: { RouteWithSecret(secret: $0, dns: dns) },
                servesNames: { _, _ in servesNames },
            ),
            sleep: sleepEvents, clock: clock,
        )
        node = try Node(port: 0, peerPort: nodePort, env: env, sources: sources, makeUpdater: setUp.makeUpdater)
    }

    /// The moment of the last heartbeat this node heard from the main machine.
    func heardAt() async -> Date {
        await node.mainMachine.pulse.heardAt
    }

    /// `route` of `GET /status`, as `devsite doctor` reads it.
    func route() async throws -> RouteState {
        try #require(await status().route)
    }

    /// `POST /route`, as `init` sends it once it stored the secret.
    func readRouteAgain() async throws -> RouteState {
        try await ask(.POST, "/route").read(RouteState.self)
    }
}

private extension MainMachine {
    struct Pulse {
        let lastBeat: Date
        let busy: Bool
        /// The machine this node follows.
        let mainIp: String?
        let connected: Bool
        /// A connection to the main machine opens.
        let connecting: Bool
        /// The node asks whether the main machine is gone.
        let checking: Bool
        let heardAt: Date
        let followers: Int
    }

    var pulse: Pulse {
        Pulse(
            lastBeat: lastBeat, busy: busy != nil, mainIp: follow?.peer.ip, connected: follow?.conn != nil,
            connecting: follow?.connecting ?? false, checking: follow?.checking ?? false,
            heardAt: follow?.lastHeartbeat ?? lastBeat, followers: followers.count,
        )
    }
}

final class TestMachines: Sendable {
    let clock = MemoryClock()
    let tailnet: MemoryTailnet
    let dns: MemorySplitDns
    private let machines = NIOLockedValueBox<[TestMachine]>([])

    /// Runs the test on new machines, and stops every node after it.
    static func run(route: [String], _ test: (TestMachines) async throws -> Void) async throws {
        let all = try TestMachines(route: route)
        do {
            try await test(all)
        } catch {
            await all.end()
            throw error
        }
        await all.end()
    }

    private init(route: [String]) throws {
        tailnet = try MemoryTailnet()
        dns = MemorySplitDns(route: route, clock: clock)
    }

    private func end() async {
        dns.gate.release()
        tailnet.reads.release()
        // Ended first, so no stop waits on a machine that gives no answer.
        clock.end()
        for machine in machines.withLockedValue({ $0 }) where machine.runs.withLockedValue({ $0 }) {
            await machine.node.stop()
        }
    }

    // MARK: - The machines

    /// Puts a machine on the tailnet whose node does not run.
    func add(_ peer: Peer) {
        add(peer, online: true)
    }

    /// online: whether Tailscale lists the machine as online.
    func add(_ peer: Peer, online: Bool) {
        tailnet.add(peer, online: online)
        tailnet.set(.ended, of: peer.ip)
    }

    @discardableResult
    func start(_ peer: Peer) async throws -> TestMachine {
        try await start(peer, MachineSetUp())
    }

    @discardableResult
    func start(_ peer: Peer, secret: String?) async throws -> TestMachine {
        try await start(peer, MachineSetUp(secret: secret))
    }

    @discardableResult
    func start(_ peer: Peer, servesNames: Bool) async throws -> TestMachine {
        try await start(peer, MachineSetUp(servesNames: servesNames))
    }

    @discardableResult
    func start(_ peer: Peer, _ setUp: MachineSetUp) async throws -> TestMachine {
        let machine = try make(peer, setUp)
        try await start(machine)
        return machine
    }

    /// A machine whose node holds its port on 127.0.0.1 and is not started.
    func make(_ peer: Peer, _ setUp: MachineSetUp) throws -> TestMachine {
        try TestMachine(peer, setUp, on: self)
    }

    func start(_ machine: TestMachine) async throws {
        tailnet.set(.inReach, of: machine.peer.ip)
        try await machine.node.start()
        await machine.node.startEvents()
        machines.withLockedValue { $0.append(machine) }
        try await settle()
    }

    /// Ends the node as a clean stop does.
    func stop(_ machine: TestMachine) async throws {
        machine.runs.withLockedValue { $0 = false }
        await machine.node.stop()
        tailnet.set(.ended, of: machine.peer.ip)
        try await settle()
    }

    /// Ends the node with no word to the others, as a crash does.
    func kill(_ machine: TestMachine) async throws {
        machine.runs.withLockedValue { $0 = false }
        clock.stop(machine.peer.ip)
        tailnet.set(.ended, of: machine.peer.ip)
        await machine.node.stop()
        try await settle()
    }

    /// The machine stops with no word to the others: it hangs, or its network is gone.
    func pause(_ machine: TestMachine, _ reach: Reach) async throws {
        machine.runs.withLockedValue { $0 = false }
        clock.stop(machine.peer.ip)
        tailnet.set(reach, of: machine.peer.ip)
        try await settle()
    }

    func resume(_ machine: TestMachine) async throws {
        machine.runs.withLockedValue { $0 = true }
        tailnet.set(.inReach, of: machine.peer.ip)
        clock.goOn(machine.peer.ip)
        try await settle()
    }

    /// macOS tells the node, and the machine sleeps once the node lets it.
    func sleep(_ machine: TestMachine) async throws {
        await machine.sleepEvents.sleep()
        // What the node sent before the sleep still arrives.
        try await settle()
        try await pause(machine, .gone)
    }

    func wake(_ machine: TestMachine) async throws {
        try await resume(machine)
        await machine.sleepEvents.wake()
        try await settle()
    }

    // MARK: - The time

    /// Moves the clock, and lets the nodes finish their work at each moment one of them waits for.
    func pass(_ seconds: Double) async throws {
        let end = clock.now.addingTimeInterval(seconds)
        while let next = clock.nextWake, next <= end {
            clock.move(to: next)
            try await settle()
        }
        clock.move(to: end)
        try await settle()
    }

    /// Returns once nothing is left for a node to do until the clock moves. The limit only ends a test whose nodes never get there.
    func settle() async throws {
        var left = ""
        let settled = await eventually(within: 60) {
            left = await self.unsettled()
            // Work can pass from a part not read yet to one read already, so only a second reading with nothing left counts.
            if left.isEmpty {
                left = await self.unsettled()
            }
            return left.isEmpty
        }
        try #require(settled, "after 60 s: \(left)")
    }

    /// What a node still does; empty for nothing.
    private func unsettled() async -> String {
        var pulses: [(machine: TestMachine, pulse: MainMachine.Pulse)] = []
        for machine in machines.withLockedValue({ $0 }) {
            await pulses.append((machine, machine.node.mainMachine.pulse))
        }
        let running = pulses.filter { $0.machine.runs.withLockedValue { $0 } }
        for (machine, pulse) in running {
            let peer = machine.peer
            let main = running.first { $0.machine.peer.ip == pulse.mainIp }
            let follows: (TestMachine, MainMachine.Pulse) -> Bool = { $1.connected && $1.mainIp == peer.ip }
            if let left = work(
                of: peer, pulse, main: main?.pulse,
                followers: running.count(where: follows) ... pulses.count(where: follows),
            ) {
                return "\(peer.machine) \(left)"
            }
        }
        return ""
    }

    /// followers: the machines that run and follow this one, and with them those that stopped with no word.
    private func work(
        of peer: Peer, _ pulse: MainMachine.Pulse, main: MainMachine.Pulse?, followers: ClosedRange<Int>,
    ) -> String? {
        let waitingRepeats = clock.waitingRepeats(peer.ip)
        if !waitingRepeats.contains(heartbeat) {
            return "starts or sends its heartbeats"
        }
        if tailnet.hasCall(from: peer.ip) {
            return "calls another machine"
        }
        if !followers.contains(pulse.followers) {
            return "takes or loses a follower"
        }
        if pulse.connecting, let ip = pulse.mainIp, tailnet.answers(ip) {
            return "connects to the main machine"
        }
        if pulse.connected, let main, pulse.heardAt < main.lastBeat {
            return "has a heartbeat on its way"
        }
        let (lost, timeLimits) = (tailnet.lostCalls(from: peer.ip), clock.timeLimits(peer.ip))
        if timeLimits.count < lost.dropped.count + lost.unanswered {
            return "starts the time limit of a call"
        }
        // The check whether the main machine is gone makes two calls at once, each with a time limit from its own start: a question, which may go out on an open connection, and a new connection.
        let waitingCalls = lost.dropped.count { $0 == peerSeconds } + lost.unanswered
        if pulse.checking, let ip = pulse.mainIp, tailnet.drops(ip), waitingCalls < 2 {
            return "starts or ends its two calls to the main machine"
        }
        // A call with no answer, or a test that holds Tailscale's API: the rest goes on only after that.
        let asks = (lost.dropped.contains(peerSeconds) || lost.unanswered > 0) && timeLimits.contains(peerSeconds)
        if asks || dns.gate.isHolding {
            return nil
        }
        if !waitingRepeats.contains(tailnetRefreshSeconds) || pulse.busy {
            return "reads the tailnet or the route"
        }
        if pulse.checking || pulse.lastBeat.timeIntervalSince(pulse.heardAt) > missedHeartbeats * heartbeat {
            return "asks whether the main machine is gone"
        }
        return nil
    }
}

// MARK: - The usual machines

extension RouteState {
    static func following(_ peer: Peer) -> RouteState {
        .follower(machine: peer.machine, ip: peer.ip)
    }
}

/// The main machine and two others, all with the secret.
func threeMachines(
    _ test: (TestMachines, _ main: TestMachine, _ first: TestMachine, _ second: TestMachine) async throws -> Void,
) async throws {
    try await TestMachines.run(route: [macBook.ip]) { machines in
        for peer in [macBook, macMini, iMac] {
            machines.add(peer)
        }
        let main = try await machines.start(macBook)
        let second = try await machines.start(macMini)
        let first = try await machines.start(iMac)
        try await machines.pass(3 * heartbeat)
        #expect(try await first.route() == .following(macBook))
        #expect(try await second.route() == .following(macBook))
        try await test(machines, main, first, second)
    }
}

/// The main machine and one other, both with the secret.
func twoMachines(
    route: [String], _ test: (TestMachines, _ main: TestMachine, _ other: TestMachine) async throws -> Void,
) async throws {
    try await TestMachines.run(route: route) { machines in
        machines.add(macBook)
        machines.add(macMini)
        let main = try await machines.start(macBook)
        let other = try await machines.start(macMini)
        try await machines.pass(3 * heartbeat)
        try await test(machines, main, other)
    }
}

/// Polls until the condition holds, for up to the limit.
func eventually(within seconds: Double, _ condition: () async throws -> Bool) async rethrows -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if try await condition() {
            return true
        }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return try await condition()
}
