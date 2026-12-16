// The split DNS route (#110) when the main machine starts, stops, sleeps, hangs, or cannot be reached.
@testable import DevsiteMainMachine
@testable import DevsiteNode
import DevsiteNodeApi
import DevsitePeers
import Foundation
import Testing

@Suite(.serialized) struct TakeoverOfThreeMachines {
    @Test func `the main machine sleeps with no word: the first of the others takes the route, the second follows it`(
    ) async throws {
        try await threeMachines { machines, main, first, second in
            let slept = machines.clock.now
            try await machines.pause(main, .gone)
            try await machines.pass(6)
            #expect(machines.dns.writes.isEmpty)
            try await machines.pass(60)
            #expect(machines.dns.writes.map(\.ip) == [iMac.ip])
            let after = try #require(machines.dns.writes.first).moment.timeIntervalSince(slept)
            // 3 missed heartbeats of 2 s, the next check of them 2 s later, and the 2.5 s a call to a machine that sleeps waits.
            #expect(after == 10.5)
            #expect(try await first.route() == .main(ip: iMac.ip))
            #expect(try await second.route() == .following(iMac))

            try await machines.resume(main)
            try await machines.pass(60)
            #expect(try await main.route() == .following(iMac))
            #expect(machines.dns.writes.map(\.ip) == [iMac.ip])
        }
    }

    @Test func `the main machine says it sleeps: the first of the other two takes the route at once`() async throws {
        try await threeMachines { machines, main, first, second in
            let slept = machines.clock.now
            try await machines.sleep(main)
            #expect(await eventually(within: 30) { machines.dns.writes.map(\.ip) == [iMac.ip] })
            #expect(machines.dns.writes.first?.moment == slept)
            try await machines.pass(30)
            #expect(try await first.route() == .main(ip: iMac.ip))
            #expect(try await second.route() == .following(iMac))
        }
    }

    @Test func `each main machine in turn sleeps, and the next of those left takes the route`() async throws {
        try await threeMachines { machines, main, first, second in
            try await machines.sleep(main)
            try await machines.pass(30)
            try await machines.sleep(first)
            try await machines.pass(30)
            #expect(machines.dns.writes.map(\.ip) == [iMac.ip, macMini.ip])
            #expect(try await second.route() == .main(ip: macMini.ip))
        }
    }
}

@Suite(.serialized) struct Takeover {
    @Test func `with no route, a machine writes its own IP, and the machine that starts later follows it`(
    ) async throws {
        try await TestMachines.run(route: []) { machines in
            machines.add(macBook)
            machines.add(macMini)
            try await machines.start(macBook)
            #expect(machines.dns.writes.map(\.ip) == [macBook.ip])
            let later = try await machines.start(macMini)
            try await machines.pass(4 * heartbeat)
            #expect(machines.dns.writes.map(\.ip) == [macBook.ip])
            #expect(try await later.route() == .following(macBook))
        }
    }

    @Test func `a machine that starts reads the route first: the main machine it names keeps it`(
    ) async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, _ in
            try await machines.pass(6 * heartbeat)
            #expect(machines.dns.writes.isEmpty)
            #expect(try await main.route() == .main(ip: macBook.ip))
        }
    }

    @Test func `a clean stop of the main machine's node moves the route at once, and the process goes on`(
    ) async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, _ in
            let stopped = machines.clock.now
            try await machines.stop(main)
            #expect(await eventually(within: 30) { machines.dns.writes.map(\.ip) == [macMini.ip] })
            #expect(machines.dns.writes.first?.moment == stopped)
            await #expect(throws: (any Error).self) { try await main.route() }
        }
    }

    @Test func `a main machine that hangs loses the route after 3 missed heartbeats, and not again when it is back`(
    ) async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, _ in
            let paused = machines.clock.now
            try await machines.pause(main, .hung)
            try await machines.pass(6 * heartbeat)
            #expect(machines.dns.writes.map(\.ip) == [macMini.ip])
            #expect(try #require(machines.dns.writes.first).moment.timeIntervalSince(paused) > 3 * heartbeat)
            try await machines.resume(main)
            try await machines.pass(20)
            #expect(machines.dns.route == [macMini.ip])
            #expect(machines.dns.writes.map(\.ip) == [macMini.ip])
            #expect(try await main.route() == .following(macMini))
        }
    }

    @Test(arguments: [Reach.hung, .ended])
    func `a main machine that hangs or whose node crashes loses the route though Tailscale reaches it`(
        reach: Reach,
    ) async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, _ in
            machines.tailnet.answersPing(macBook.ip)
            if reach == .ended {
                try await machines.kill(main)
            } else {
                try await machines.pause(main, reach)
            }
            try await machines.pass(3 * heartbeat)
            #expect(machines.dns.writes.isEmpty)
            try await machines.pass(3 * heartbeat)
            #expect(machines.dns.writes.map(\.ip) == [macMini.ip])
        }
    }

    @Test func `two machines whose nodes cannot reach each other leave the route with the main machine`(
    ) async throws {
        try await TestMachines.run(route: [macBook.ip]) { machines in
            for peer in [macBook, macMini] {
                machines.add(peer)
                machines.tailnet.answersPing(peer.ip)
            }
            try await machines.start(macBook)
            let other = try await machines.start(macMini)
            machines.tailnet.set(.blocked, of: macBook.ip)
            machines.tailnet.set(.blocked, of: macMini.ip)
            machines.tailnet.cut(macBook.ip)
            try await machines.pass(12 * heartbeat)
            #expect(machines.dns.writes.isEmpty)
            #expect(try await other.route() == .following(macBook))
        }
    }

    @Test func `a node follows the main machine again once no firewall closes its connections`() async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, other in
            machines.tailnet.answersPing(macBook.ip)
            machines.tailnet.set(.blocked, of: macBook.ip)
            machines.tailnet.cut(macBook.ip)
            try await machines.pass(12 * heartbeat)
            machines.tailnet.set(.inReach, of: macBook.ip)
            try await machines.pass(4 * heartbeat)
            #expect(await main.node.mainMachine.followers.count == 1)
            #expect(await other.heardAt() == machines.clock.now)
            #expect(machines.dns.writes.isEmpty)
        }
    }

    @Test func `a machine that takes over writes nothing when another machine already moved the route`(
    ) async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, other in
            machines.dns.route = [macMini.ip]
            try await machines.stop(main)
            try await machines.pass(4 * heartbeat)
            #expect(machines.dns.writes.isEmpty)
            #expect(try await other.route() == .main(ip: macMini.ip))
        }
    }

    @Test func `a main machine on a fallback port sends its heartbeats, and moves back, so the route stays`(
    ) async throws {
        let program = try DevServer()
        defer { program.stop() }
        try await TestMachines.run(route: [macBook.ip]) { machines in
            machines.add(macBook)
            machines.add(macMini)
            machines.tailnet.occupy(macBook.ip, port: nodePort, by: program.port)
            let main = try await machines.start(macBook)
            let other = try await machines.start(macMini)
            try await machines.pass(20)
            #expect(try await main.tailnetListener() == "\(macBook.ip):\(nodePort + 1)")
            #expect(machines.dns.writes.isEmpty)
            #expect(try await other.route() == .following(macBook))
            machines.tailnet.free(macBook.ip, port: nodePort)
            try await machines.pass(20)
            #expect(try await main.tailnetListener() == "\(macBook.ip):\(nodePort)")
            #expect(machines.dns.writes.isEmpty)
            #expect(try await other.route() == .following(macBook))
        }
    }
}

private extension TestMachine {
    /// The address the node listens on for the others, as `GET /status` names it.
    func tailnetListener() async throws -> String? {
        struct Status: Decodable {
            let tailnetListeners: [Listener]
        }
        struct Listener: Decodable {
            let address: String
            let fallback: String?
        }
        let listener = try await JSONDecoder().decode(Status.self, from: call("GET", "/status")).tailnetListeners.first
        return listener?.fallback ?? listener?.address
    }
}
