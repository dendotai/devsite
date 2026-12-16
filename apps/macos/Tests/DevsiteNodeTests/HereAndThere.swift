// Two machines of one tailnet as one of them sees them: `here`, and the other machine `there`. Neither holds the Tailscale secret, so no split DNS route is in play.
import DevsiteMachine
import DevsiteNodeApi
@testable import DevsitePeers
import Foundation
import NIOHTTP1
import NIOPosix
import Testing

let here = macBook
let there = macMini

/// The text of a refused start of `web`, which runs there in `~/Projects/acme-web`.
let webRunsThere = "web.internal runs on Mac mini from ~/Projects/acme-web"

/// Runs the test on machines of which none runs yet; a test can take ports before it starts them.
func hereAndThere(_ test: (TestMachines) async throws -> Void) async throws {
    try await TestMachines.run(route: []) { machines in
        machines.add(here)
        machines.add(there)
        try await test(machines)
    }
}

extension TestMachines {
    @discardableResult
    func startQuiet(_ peer: Peer) async throws -> TestMachine {
        try await start(peer, .withNoSecret)
    }

    @discardableResult
    func startQuiet(_ peer: Peer, home: ScratchHome) async throws -> TestMachine {
        var setUp = MachineSetUp.withNoSecret
        setUp.home = home
        return try await start(peer, setUp)
    }

    func startBoth() async throws -> (here: TestMachine, there: TestMachine) {
        try await (startQuiet(here), startQuiet(there))
    }

    /// The program holds the port every node listens on first at the machine's Tailscale IP, and each fallback port.
    func occupyEveryPort(of peer: Peer, by program: DevServer) {
        for port in [nodePort] + fallbackPorts(nodePort) {
            tailnet.occupy(peer.ip, port: port, by: program.port)
        }
    }

    func freeEveryPort(of peer: Peer) {
        for port in [nodePort] + fallbackPorts(nodePort) {
            tailnet.free(peer.ip, port: port)
        }
    }

    /// A request from one machine to a port of another over the tailnet, as that machine's node sends it.
    func call(from caller: Peer, to ip: String, port: Int, _ request: BrowserRequest) async throws -> Answer {
        let tailscale = tailnet.tailscale(of: caller, clock: clock.clock(of: caller.ip))
        let browser = try await Browser { setUp in
            tailscale.connect(
                to: ip, port: port, within: peerSeconds, on: MultiThreadedEventLoopGroup.singleton.next(), setUp: setUp,
            )
        }
        defer { browser.close() }
        var sent = request
        sent.headers.add(name: protocolHeader, value: String(peerProtocol))
        return try await browser.send(sent)
    }
}

extension TestMachine {
    /// `web` runs on this machine in `~/Projects/acme-web`.
    func startWeb(on devServer: DevServer) async throws {
        try await start("web", StartBody(port: devServer.port, folder: "\(home.path)/Projects/acme-web"))
    }

    /// Whether a start of `web` is refused, as the name is live on the other machine.
    func refusesWeb() async throws -> Bool {
        let answer = try await start("web", StartBody(port: 1001))
        guard answer.status == 409 else { return false }
        #expect(try errorText(answer) == webRunsThere)
        return true
    }

    func savePeerPort(_ port: Int, of machine: String) async throws -> Answer {
        try await ask(.POST, "/peer-ports", body: #"{"machine":"\#(machine)","port":\#(port)}"#)
    }
}
