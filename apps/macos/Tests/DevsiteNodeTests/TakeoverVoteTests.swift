// Which machine writes the split DNS route (#110): the secret, the vote among the nodes that answer, and whether the machine serves `.internal` names.
@testable import DevsiteMainMachine
@testable import DevsiteNode
import DevsiteNodeApi
import DevsitePeers
import Testing

private let refusedSecret = "tskey-client-k999CNTRL-wrong"
/// A main machine Tailscale does not list, where no node answers: the machines that follow it vote at one moment.
private let lostMain = "100.90.9.9"

/// Passes the 3 missed heartbeats, the 2.5 s a call to a lost machine waits, and the vote.
private let takeoverSeconds = 6 * heartbeat

@Suite(.serialized) struct TakeoverVote {
    @Test func `a machine with no secret in its Keychain never writes the route; one that has it does`(
    ) async throws {
        try await TestMachines.run(route: []) { machines in
            machines.add(macMini)
            machines.add(macBook)
            let without = try await machines.start(macMini, secret: nil)
            try await machines.pass(20)
            #expect(machines.dns.writes.isEmpty)
            #expect(try await without.route() == .noSecret)
            try await machines.start(macBook)
            try await machines.pass(20)
            #expect(machines.dns.writes.map(\.ip) == [macBook.ip])
        }
    }

    @Test func `a node reads a replaced secret at once when init asks it for the route`() async throws {
        try await TestMachines.run(route: [macBook.ip]) { machines in
            machines.add(macBook)
            let machine = try await machines.start(macBook)
            #expect(try await machine.route() == .main(ip: macBook.ip))
            machine.secret.withLockedValue { $0 = refusedSecret }
            #expect(try await machine.readRouteAgain() == .unknown(why: "Tailscale's API gave no answer"))
        }
    }

    @Test func `a machine whose secret Tailscale refuses does not hold up the takeover of another`() async throws {
        try await TestMachines.run(route: []) { machines in
            machines.add(macMini)
            machines.add(macBook)
            try await machines.start(macMini, secret: refusedSecret)
            try await machines.start(macBook)
            try await machines.pass(20)
            #expect(machines.dns.writes.map(\.ip) == [macBook.ip])
            machines.dns.route = [lostMain]
            try await machines.pass(60)
            #expect(machines.dns.writes.map(\.ip) == [macBook.ip, macBook.ip])
        }
    }

    @Test func `of the nodes that answer, only the machine whose device name sorts first writes`() async throws {
        try await TestMachines.run(route: [lostMain]) { machines in
            for peer in [macBook, macMini, iMac] {
                machines.add(peer)
            }
            for peer in [macBook, macMini, iMac] {
                try await machines.start(peer)
            }
            try await machines.pass(takeoverSeconds)
            #expect(machines.dns.writes.map(\.ip) == [iMac.ip])
        }
    }

    @Test func `of two machines with one device name, one writes`() async throws {
        let twin = Peer(machine: macMini.machine, ip: "100.64.0.4")
        try await TestMachines.run(route: [lostMain]) { machines in
            for peer in [macMini, twin] {
                machines.add(peer)
            }
            try await machines.start(macMini)
            try await machines.start(twin)
            try await machines.pass(takeoverSeconds)
            // The one whose IP sorts last, as every version of devsite chooses.
            #expect(machines.dns.writes.map(\.ip) == [twin.ip])
        }
    }

    @Test func `a machine that Tailscale marks offline still votes when its node answers`() async throws {
        try await TestMachines.run(route: [lostMain]) { machines in
            machines.add(macMini)
            machines.add(iMac, online: false)
            try await machines.start(macMini)
            try await machines.start(iMac)
            try await machines.pass(takeoverSeconds)
            #expect(machines.dns.writes.map(\.ip) == [iMac.ip])
        }
    }

    @Test func `a program that is no node on the main machine's port does not count as an answer`(
    ) async throws {
        let program = try DevServer()
        defer { program.stop() }
        try await TestMachines.run(route: [macBook.ip]) { machines in
            machines.add(macBook)
            machines.add(macMini)
            machines.tailnet.set(.inReach, of: macBook.ip)
            machines.tailnet.occupy(macBook.ip, port: nodePort, by: program.port)
            try await machines.start(macMini)
            try await machines.pass(takeoverSeconds)
            #expect(machines.dns.writes.map(\.ip) == [macMini.ip])
        }
    }

    @Test func `a machine that serves no .internal names does not take over, so the route stays`() async throws {
        try await TestMachines.run(route: [macBook.ip]) { machines in
            machines.add(macBook)
            machines.add(macMini)
            let main = try await machines.start(macBook)
            let other = try await machines.start(macMini, servesNames: false)
            #expect(try await other.route() == .following(macBook))
            try await machines.stop(main)
            try await machines.pass(takeoverSeconds)
            #expect(machines.dns.writes.isEmpty)
        }
    }

    @Test func `with no route, a machine that serves no names leaves it, and a later one that does writes it`(
    ) async throws {
        try await TestMachines.run(route: []) { machines in
            machines.add(macBook)
            machines.add(macMini)
            try await machines.start(macBook, servesNames: false)
            try await machines.pass(20)
            #expect(machines.dns.writes.isEmpty)
            try await machines.start(macMini)
            try await machines.pass(20)
            #expect(machines.dns.writes.map(\.ip) == [macMini.ip])
        }
    }
}
