// Nodes on two machines of one tailnet (#66): how they find each other, and the start that a live name on the other machine refuses.
import DevsiteNodeApi
@testable import DevsitePeers
import Foundation
import NIOConcurrencyHelpers
import NIOHTTP1
import Testing

struct AStartOfANameOnTwoMachines {
    @Test func `it is refused while the name is live on the other machine, with the machine and the folder there`(
    ) async throws {
        let vite = try DevServer()
        defer { vite.stop() }
        try await hereAndThere { machines in
            let (here, there) = try await machines.startBoth()
            try await there.startWeb(on: vite)
            let answer = try await here.start("web", StartBody(port: vite.port))
            #expect(answer.status == 409)
            #expect(try errorText(answer) == webRunsThere)
            #expect(try await here.status().projects["web"] == nil)
        }
    }

    @Test func `a name the other machine only shows the offline page for starts here`() async throws {
        let gone = try ClosedPort()
        try await hereAndThere { machines in
            let (here, there) = try await machines.startBoth()
            try await there.start("web", StartBody(port: gone.port))
            // On a busy machine the check's 300 ms can end before the refusal is read, and the next one asks again.
            #expect(try await eventually(within: 30) { try await there.status().projects["web"]?.live == false })
            #expect(try await here.start("web", StartBody(port: 1001)).status == 200)
        }
    }

    @Test func `a machine whose node does not run blocks no start`() async throws {
        try await hereAndThere { machines in
            let here = try await machines.startQuiet(here)
            #expect(try await here.start("web", StartBody(port: 1001)).status == 200)
        }
    }

    @Test func `a machine on another protocol blocks no start`() async throws {
        let older = try DevServer { _ in .status(.badRequest, [protocolHeader: "0"]) }
        defer { older.stop() }
        try await hereAndThere { machines in
            machines.tailnet.set(.inReach, of: there.ip)
            machines.tailnet.occupy(there.ip, port: nodePort, by: older.port)
            let here = try await machines.startQuiet(here)
            #expect(try await here.start("web", StartBody(port: 1001)).status == 200)
        }
    }
}

struct WhoANodeAnswersOnTheTailnet {
    @Test func `a device of another Tailscale user gets a 403, so a name live there blocks no start of its own`(
    ) async throws {
        let vite = try DevServer()
        defer { vite.stop() }
        try await hereAndThere { machines in
            machines.tailnet.giveToAnotherUser(here.ip)
            let (here, there) = try await machines.startBoth()
            try await there.startWeb(on: vite)
            #expect(try await here.start("web", StartBody(port: 1001)).status == 200)
            let address = addressOf(there.peer.ip, nodePort)
            let question = BrowserRequest(host: address, path: "/projects/web")
            let answer = try await machines.call(from: here.peer, to: there.peer.ip, port: nodePort, question)
            #expect(answer.status == 403)
        }
    }

    @Test func `no device gets a dev server's answer: other devices reach them through Caddy`() async throws {
        let vite = try DevServer(named: "web")
        defer { vite.stop() }
        try await hereAndThere { machines in
            let (here, there) = try await machines.startBoth()
            try await there.startWeb(on: vite)
            let page = BrowserRequest(host: "web.internal")
            let answer = try await machines.call(from: here.peer, to: there.peer.ip, port: nodePort, page)
            #expect(answer.status == 404)
            #expect(!answer.body.contains("web /"))
        }
    }
}

/// `GET /peers`, which `doctor` shows.
struct TheListOfTheOtherMachines {
    /// What this machine's node lists while the program answers at the other machine's port.
    private func listed(_ program: DevServer) async throws -> [PeerState] {
        defer { program.stop() }
        var list: [PeerState] = []
        try await hereAndThere { machines in
            machines.tailnet.set(.inReach, of: there.ip)
            machines.tailnet.occupy(there.ip, port: nodePort, by: program.port)
            list = try await machines.startQuiet(here).peers()
        }
        return list
    }

    private func states(_ state: PeerState.State) -> [PeerState] {
        [PeerState(machine: "Mac mini", ip: there.ip, port: nodePort, state: state)]
    }

    @Test func `a machine whose node speaks another protocol is listed with that protocol`() async throws {
        let newer = try DevServer { _ in .status(.badRequest, [protocolHeader: "2"]) }
        #expect(try await listed(newer) == states(.otherProtocol(2)))
    }

    @Test func `a machine where another program holds the port is listed as not a node`() async throws {
        #expect(try await listed(DevServer(named: "hello")) == states(.notANode(programOnUpMachine: false)))
    }

    @Test func `a machine with nothing on the port is refused: it has no devsite, or its node stopped`() async throws {
        try await hereAndThere { machines in
            let list = try await machines.startQuiet(here).peers()
            #expect(list == states(.refused))
        }
    }

    @Test func `a machine that takes the call and never replies is listed as timeout`() async throws {
        try await hereAndThere { machines in
            let (here, there) = try await machines.startBoth()
            try await machines.pause(there, .hung)
            async let list = here.peers()
            #expect(await eventually(within: 60) { machines.tailnet.lostCalls(from: here.peer.ip).unanswered > 0 })
            try await machines.settle()
            try await machines.pass(peerSeconds)
            #expect(try await list == states(.timeout))
        }
    }
}

@Test func `a node takes its first request only once it has read the tailnet, so it knows the other machines`(
) async throws {
    try await hereAndThere { machines in
        let node = try machines.make(here, .withNoSecret)
        machines.tailnet.reads.hold()
        async let started: Void = machines.start(node)
        #expect(await eventually(within: 60) { machines.tailnet.reads.isHolding })
        let answered = NIOLockedValueBox(false)
        let asking = Task {
            let status = try await node.status()
            answered.withLockedValue { $0 = true }
            return status
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!answered.withLockedValue { $0 })
        machines.tailnet.reads.release()
        try await started
        #expect(try await asking.value.tailnetListeners?.count == 1)
    }
}
