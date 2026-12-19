// The connection for heartbeats between a node and the main machine (#110): cut, back, late, and with a route that moved meanwhile.
@testable import DevsiteMainMachine
@testable import DevsiteNode
import DevsiteNodeApi
import DevsitePeers
import Foundation
import Testing

@Suite(.serialized) struct Heartbeats {
    @Test func `a main machine that no node follows finds out that the route moved`() async throws {
        try await TestMachines.run(route: [macBook.ip]) { machines in
            machines.add(macBook)
            machines.add(macMini)
            let main = try await machines.start(macBook)
            try await machines.start(macMini, secret: nil)
            try await machines.pass(12)
            machines.dns.route = [macMini.ip]
            try await machines.pass(20)
            #expect(try await main.route() == .main(ip: macBook.ip))
            try await machines.pass(10)
            #expect(try await main.route() == .following(macMini))
        }
    }

    @Test func `a main machine that hung for 10 s reads the route again once it goes on`() async throws {
        try await TestMachines.run(route: [macBook.ip]) { machines in
            machines.add(macBook)
            machines.add(macMini)
            let main = try await machines.start(macBook)
            // Past the first read again, so the next one with no such stop comes 30 s later.
            try await machines.pass(12)
            try await machines.pause(main, .hung)
            let reads = machines.dns.reads
            try await machines.pass(10)
            try await machines.resume(main)
            try await machines.pass(10)
            #expect(machines.dns.reads > reads)
            #expect(try await main.route() == .main(ip: macBook.ip))
        }
    }

    @Test func `a main machine that loses a follower reads the route again, until Tailscale's API answers`(
    ) async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, other in
            // Past the first read again, so the next one of its own comes 30 s later.
            try await machines.pass(6)
            machines.dns.route = [macMini.ip]
            machines.dns.setDown(true)
            try await machines.kill(other)
            #expect(try await main.route() == .main(ip: macBook.ip))
            machines.dns.setDown(false)
            try await machines.pass(10)
            #expect(try await main.route() == .following(macMini))
            #expect(machines.dns.writes.isEmpty)
        }
    }

    @Test func `a cut connection to the main machine moves the route after 3 missed heartbeats`() async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, other in
            let heard = await other.heardAt()
            try await machines.kill(main)
            try await machines.pass(30)
            #expect(machines.dns.writes.map(\.ip) == [macMini.ip])
            let after = try #require(machines.dns.writes.first).moment.timeIntervalSince(heard)
            // 3 heartbeats of 2 s, and the next check of them 2 s later.
            #expect(after == 8)
        }
    }

    @Test func `a connection to the main machine that is cut and comes back at once moves nothing`() async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, other in
            machines.tailnet.cut(macBook.ip)
            #expect(await eventually(within: 30) { await main.node.mainMachine.followers.isEmpty })
            try await machines.pass(8 * heartbeat)
            #expect(await main.node.mainMachine.followers.count == 1)
            #expect(await other.heardAt() == machines.clock.now)
            #expect(machines.dns.writes.isEmpty)
        }
    }

    @Test func `a node finds out that the route moved, and takes over when the new main machine is gone`(
    ) async throws {
        try await twoMachines(route: [macBook.ip]) { machines, _, other in
            // A third machine took the route over, and no node answers there.
            machines.dns.route = ["100.90.9.9"]
            try await machines.pass(60)
            #expect(machines.dns.writes.map(\.ip) == [macMini.ip])
            #expect(try await other.route() == .main(ip: macMini.ip))
        }
    }

    @Test func `a main machine that goes while this node reads the route moves it at once`() async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, other in
            machines.dns.gate.hold()
            async let read = other.readRouteAgain()
            #expect(await eventually(within: 30) { machines.dns.gate.isHolding })
            let went = machines.clock.now
            try await machines.stop(main)
            machines.dns.gate.release()
            #expect(await eventually(within: 30) { machines.dns.writes.map(\.ip) == [macMini.ip] })
            #expect(machines.dns.writes.first?.moment == went)
            _ = try await read
        }
    }

    @Test func `a main machine that stalls for less than 3 heartbeats sends the next one at once`() async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, other in
            let heard = await other.heardAt()
            try await machines.pause(main, .hung)
            try await machines.pass(2.5 * heartbeat)
            #expect(await other.heardAt() == heard)
            try await machines.resume(main)
            #expect(await other.heardAt() == machines.clock.now)
            try await machines.pass(6 * heartbeat)
            #expect(machines.dns.writes.isEmpty)
        }
    }
}
