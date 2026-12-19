// The port a node listens on for the other machines: the one every node uses, a fallback port while another program holds it, or one the OS gives (#127), and how the other machines learn it.
import DevsiteNodeApi
@testable import DevsitePeers
import Foundation
import NIOCore
import NIOPosix
import Testing

/// A program on a port that speaks no HTTP: it sends its greeting and closes.
private func programWithNoHttp() throws -> any Channel {
    try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .childChannelInitializer { channel in
            channel.eventLoop.execute {
                channel.writeAndFlush(ByteBuffer(string: "SSH-2.0-OpenSSH\r\n")).whenComplete { _ in
                    channel.close(promise: nil)
                }
            }
            return channel.eventLoop.makeSucceededVoidFuture()
        }
        .bind(host: "127.0.0.1", port: 0).wait()
}

struct AFallbackPort {
    private let program: DevServer

    init() throws {
        program = try DevServer(named: "hello")
    }

    @Test func `a node whose port is taken shows it with the fallback port, and moves back once the port is free`(
    ) async throws {
        try await hereAndThere { machines in
            machines.tailnet.occupy(there.ip, port: nodePort, by: program.port)
            let (here, there) = try await machines.startBoth()
            let ip = there.peer.ip
            let onFallback = TailnetListener(
                address: "\(ip):\(nodePort)", error: "EADDRINUSE", fallback: "\(ip):\(nodePort + 1)",
            )
            let taken = try await there.status()
            #expect(taken.tailnetListeners == [onFallback])
            // `doctor` reads the firewall from this answer, so it stays open while another program holds the port.
            #expect(taken.answersOnTailnet == nil)
            let hello = BrowserRequest(host: "\(ip):\(nodePort + 1)", path: "/hello")
            let answer = try await machines.call(from: here.peer, to: ip, port: nodePort + 1, hello)
            #expect(answer.headers.first(name: protocolHeader) == "1")

            machines.tailnet.free(ip, port: nodePort)
            try await machines.pass(tailnetRefreshSeconds)
            let back = TailnetListener(address: "\(ip):\(nodePort)", error: nil, fallback: nil)
            let moved = try await there.status()
            #expect(moved.tailnetListeners == [back])
            #expect(moved.answersOnTailnet == true)
            #expect(await eventually(within: 30) { !machines.tailnet.listens(ip, port: nodePort + 1) })
        }
    }

    @Test func `a fallback port another program also holds is skipped for the next one`() async throws {
        try await hereAndThere { machines in
            machines.tailnet.occupy(here.ip, port: nodePort, by: program.port)
            machines.tailnet.occupy(here.ip, port: nodePort + 1, by: program.port)
            let node = try await machines.startQuiet(here)
            let listener = TailnetListener(
                address: "\(here.ip):\(nodePort)", error: "EADDRINUSE", fallback: "\(here.ip):\(nodePort + 2)",
            )
            #expect(try await node.status().tailnetListeners == [listener])
        }
    }

    @Test func `the other machine finds the node there, so a start of a name live there is refused`() async throws {
        try await hereAndThere { machines in
            machines.tailnet.occupy(there.ip, port: nodePort, by: program.port)
            let (here, there) = try await machines.startBoth()
            try await there.startWeb(on: program)
            #expect(try await here.refusesWeb())
            #expect(try await here.peers() == [
                PeerState(machine: "Mac mini", ip: there.peer.ip, port: nodePort + 1, state: .sameProtocol),
            ])
        }
    }

    @Test func `so it does when the program on the port speaks no HTTP`() async throws {
        let other = try programWithNoHttp()
        defer { other.close(promise: nil) }
        let port = try #require(other.localAddress?.port)
        try await hereAndThere { machines in
            machines.tailnet.occupy(there.ip, port: nodePort, by: port)
            let (here, there) = try await machines.startBoth()
            try await there.startWeb(on: program)
            #expect(try await here.refusesWeb())
        }
    }

    @Test func `a node that moved back to its port is found there`() async throws {
        try await hereAndThere { machines in
            machines.tailnet.occupy(there.ip, port: nodePort, by: program.port)
            let (here, there) = try await machines.startBoth()
            try await there.startWeb(on: program)
            #expect(try await here.refusesWeb())
            machines.tailnet.free(there.peer.ip, port: nodePort)
            try await machines.pass(tailnetRefreshSeconds)
            #expect(await eventually(within: 30) { !machines.tailnet.listens(there.peer.ip, port: nodePort + 1) })
            #expect(try await here.refusesWeb())
        }
    }
}

struct APortTheOsGives {
    private let program: DevServer

    init() throws {
        program = try DevServer(named: "hello")
    }

    @Test func `the node tells it to the other machine, so a start of a name live there is refused`() async throws {
        try await hereAndThere { machines in
            machines.occupyEveryPort(of: there, by: program)
            let (here, there) = try await machines.startBoth()
            try await there.startWeb(on: program)
            #expect(try await here.refusesWeb())
            let given = try there.home.fallbackPort()
            #expect(!(nodePort ... nodePort + 4).contains(given))
            #expect(try here.home.peerPorts() == [there.peer.ip: given])
            #expect(try await here.peers() == [
                PeerState(machine: "Mac mini", ip: there.peer.ip, port: given, state: .sameProtocol),
            ])
        }
    }

    @Test func `the node listens on it again after a restart`() async throws {
        try await hereAndThere { machines in
            let home = ScratchHome()
            machines.occupyEveryPort(of: here, by: program)
            let first = try await machines.startQuiet(here, home: home)
            let given = try home.fallbackPort()
            let listener = TailnetListener(
                address: "\(here.ip):\(nodePort)", error: "EADDRINUSE", fallback: "\(here.ip):\(given)",
            )
            #expect(try await first.status().tailnetListeners == [listener])
            try await machines.stop(first)
            machines.occupyEveryPort(of: here, by: program)
            let again = try await machines.startQuiet(here, home: home)
            #expect(try await again.status().tailnetListeners == [listener])
        }
    }

    @Test func `one told by a device of another Tailscale user is not saved`() async throws {
        try await hereAndThere { machines in
            machines.tailnet.giveToAnotherUser(here.ip)
            let there = try await machines.startQuiet(there)
            machines.occupyEveryPort(of: here, by: program)
            let here = try await machines.startQuiet(here)
            _ = try here.home.fallbackPort()
            #expect(try there.home.peerPorts().isEmpty)
        }
    }

    @Test func `a node that gets its own port back closes it, and tells the other machine`() async throws {
        try await hereAndThere { machines in
            machines.occupyEveryPort(of: there, by: program)
            let (here, there) = try await machines.startBoth()
            let given = try there.home.fallbackPort()
            #expect(try here.home.peerPorts() == [there.peer.ip: given])
            machines.freeEveryPort(of: there.peer)
            try await machines.pass(tailnetRefreshSeconds)
            #expect(try await eventually(within: 30) { try here.home.peerPorts().isEmpty })
            #expect(await eventually(within: 30) { !machines.tailnet.listens(there.peer.ip, port: given) })
            try await there.startWeb(on: program)
            #expect(try await here.refusesWeb())
        }
    }
}

/// A port of the other machine in this machine's state file, as an earlier run left it.
struct ASavedPort {
    private let saved = 52011
    private let home: ScratchHome
    private let vite: DevServer

    init() throws {
        home = try ScratchHome(peerPorts: [there.ip: saved])
        vite = try DevServer(named: "web")
    }

    @Test(arguments: [false, true])
    func `one where no node answers is deleted, and the call goes to the peer port`(
        anotherProgramListens: Bool,
    ) async throws {
        try await hereAndThere { machines in
            let there = try await machines.startQuiet(there)
            if anotherProgramListens {
                machines.tailnet.occupy(there.peer.ip, port: saved, by: vite.port)
            }
            try await there.startWeb(on: vite)
            let here = try await machines.startQuiet(here, home: home)
            #expect(try await here.refusesWeb())
            // The refusal can come through another call than the one that deletes the port, so it may come first.
            #expect(try await eventually(within: 30) { try home.peerPorts().isEmpty })
        }
    }

    /// The saved port drops each call, so a call there alone would never clear it.
    @Test func `one is deleted when the other machine's node starts on the peer port, and tells so`(
    ) async throws {
        try await hereAndThere { machines in
            machines.tailnet.silence(there.ip, port: saved)
            try await machines.startQuiet(here, home: home)
            #expect(try home.peerPorts() == [there.ip: saved])
            try await machines.startQuiet(there)
            #expect(try await eventually(within: 30) { try home.peerPorts().isEmpty })
        }
    }
}

/// From `init --peer-port`, for two machines whose ports are all taken, as then neither can tell the other its port (#171).
struct APortSavedByHand {
    private let program: DevServer

    init() throws {
        program = try DevServer(named: "web")
    }

    @Test func `with every port taken on both machines, one saved on each lets a start be refused`() async throws {
        try await hereAndThere { machines in
            machines.occupyEveryPort(of: here, by: program)
            machines.occupyEveryPort(of: there, by: program)
            let (here, there) = try await machines.startBoth()
            let hereGiven = try here.home.fallbackPort()
            let thereGiven = try there.home.fallbackPort()
            #expect(try await here.savePeerPort(thereGiven, of: "Mac mini").status == 200)
            #expect(try await there.savePeerPort(hereGiven, of: "MacBook Pro").status == 200)
            try await there.startWeb(on: program)
            #expect(try await here.refusesWeb())
            #expect(try here.home.peerPorts() == [there.peer.ip: thereGiven])
        }
    }

    @Test func `one that nothing listens on is deleted, and the call goes to the peer port`() async throws {
        try await hereAndThere { machines in
            let (here, there) = try await machines.startBoth()
            #expect(try await here.savePeerPort(52011, of: "Mac mini").status == 200)
            #expect(try here.home.peerPorts() == [there.peer.ip: 52011])
            try await there.startWeb(on: program)
            #expect(try await here.refusesWeb())
            #expect(try here.home.peerPorts().isEmpty)
        }
    }

    @Test func `one for a machine Tailscale does not list is refused, and names the machine`() async throws {
        try await hereAndThere { machines in
            let here = try await machines.startQuiet(here)
            let answer = try await here.savePeerPort(52011, of: "Mac Studio")
            #expect(answer.status == 400)
            #expect(try errorText(answer) == "Tailscale lists no machine of your user named Mac Studio")
            #expect(try here.home.peerPorts().isEmpty)
        }
    }

    @Test func `one that is no port is refused, and names the value`() async throws {
        try await hereAndThere { machines in
            let answer = try await machines.startQuiet(here).savePeerPort(70000, of: "Mac mini")
            #expect(answer.status == 400)
            #expect(try errorText(answer) == "70000 is not a port (1-65535)")
        }
    }
}
