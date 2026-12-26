// The relay (#109): a request to this machine's node for a name live on the other machine goes over HTTPS to that machine's Caddy, checked against this machine's CA root.
@testable import DevsiteMainMachine
@testable import DevsiteNode
import DevsiteNodeApi
@testable import DevsitePeers
import Foundation
import NIOConcurrencyHelpers
import NIOHTTP1
import Testing

/// The other machine. The relay opens a real connection to its Tailscale IP, so the IP is one of this machine.
private let machineWithCaddy = Peer(machine: "Mac mini", ip: "127.0.0.1")

/// What a relay test sets before the two nodes start.
struct RelaySetUp {
    /// The port of the other machine's Caddy.
    var caddyPort: Int
    var env: [String: String] = [:]
    /// The other machine's node follows this one's as the main machine, and so holds a heartbeat connection to it.
    var follows = false
}

/// Runs the test on two machines whose Caddys share one port, with the shared root in this machine's Caddy.
func relayMachines(
    _ setUp: RelaySetUp,
    _ test: (_ machines: TestMachines, _ here: TestMachine, _ there: TestMachine) async throws -> Void,
) async throws {
    let body = try String(
        bytes: JSONEncoder().encode(["id": "local", "root_certificate": TestCa.shared.get().root]), encoding: .utf8,
    ) ?? ""
    let admin = try DevServer { $0.head.uri == "/pki/ca/local" ? .text(body) : .status(.notFound, [:]) }
    defer { admin.stop() }
    try await TestMachines.run(route: setUp.follows ? [here.ip] : []) { machines in
        machines.add(here)
        machines.add(machineWithCaddy)
        var machine = setUp.follows ? MachineSetUp() : .withNoSecret
        machine.env = [
            "DEVSITE_PEER_CADDY_PORT": String(setUp.caddyPort),
            "DEVSITE_CADDY_ADMIN": "http://127.0.0.1:\(admin.port)",
        ].merging(setUp.env) { $1 }
        let here = try await machines.start(here, machine)
        machine.home = ScratchHome()
        let there = try await machines.start(machineWithCaddy, machine)
        if setUp.follows {
            try await machines.pass(2 * heartbeat)
            #expect(await here.node.mainMachine.followers.count == 1)
        }
        try await test(machines, here, there)
    }
}

/// As above, with a Caddy on the other machine whose certificate `root` signs.
func relayMachines(
    signedBy root: TestCa, follows: Bool,
    _ test: (
        _ machines: TestMachines, _ here: TestMachine, _ there: TestMachine, _ caddy: CaddyStandIn,
    ) async throws -> Void,
) async throws {
    let caddy = try await CaddyStandIn(signedBy: root)
    defer { caddy.stop() }
    try await relayMachines(RelaySetUp(caddyPort: caddy.port, follows: follows)) { machines, here, there in
        caddy.serve(nodeAt: there.port)
        try await test(machines, here, there, caddy)
    }
}

/// As above, with the shared root and no heartbeats.
func relayMachines(
    _ test: (
        _ machines: TestMachines, _ here: TestMachine, _ there: TestMachine, _ caddy: CaddyStandIn,
    ) async throws -> Void,
) async throws {
    try await relayMachines(signedBy: TestCa.shared.get(), follows: false, test)
}

struct ANameLiveOnTheOtherMachine {
    @Test func `a request gets that machine's dev server's answer`() async throws {
        let vite = try DevServer(named: "web")
        defer { vite.stop() }
        try await relayMachines { _, here, there, _ in
            try await there.start("web", on: vite)
            let answer = try await here.visit("web.internal", "/src/main.ts")
            #expect(answer.status == 200)
            #expect(answer.body == "web /src/main.ts host=web.internal")
        }
    }

    @Test func `a page's 300 requests, 50 at a time, share one connection to its Caddy past its stream limit`(
    ) async throws {
        let vite = try DevServer(named: "web")
        defer { vite.stop() }
        try await relayMachines { _, here, there, caddy in
            try await there.start("web", on: vite)
            let port = here.port
            let wrong = try await withThrowingTaskGroup(of: [String].self) { group in
                for nth in 0 ..< 50 {
                    group.addTask {
                        let browser = try await Browser(nodePort: port)
                        defer { browser.close() }
                        var wrong: [String] = []
                        for module in 0 ..< 6 {
                            let path = "/src/module-\(nth)-\(module).ts"
                            let body = try await browser.send(BrowserRequest(host: "web.internal", path: path)).body
                            if body != "web \(path) host=web.internal" {
                                wrong.append(body)
                            }
                        }
                        return wrong
                    }
                }
                return try await group.reduce(into: []) { $0 += $1 }
            }
            #expect(wrong.isEmpty)
            #expect(caddy.connections == 1)
        }
    }

    @Test func `a page that loads for longer than 5 s gets every answer while that machine's node answers no question`(
    ) async throws {
        let vite = try DevServer()
        defer { vite.stop() }
        try await relayMachines { machines, here, there, caddy in
            try await there.start("web", on: vite)
            #expect(try await here.visit("web.internal", "/first").status == 200)
            // As when a page's burst keeps that node's loop too busy to answer in time.
            caddy.answerItself()
            try await machines.kill(there)
            for second in 1 ... 7 {
                try await machines.pass(1)
                #expect(try await here.visit("web.internal", "/m\(second)").body == "caddy /m\(second)")
            }
        }
    }

    @Test func `each of 6 answers of 4 MB at once comes through whole`() async throws {
        let size = 4 * 1024 * 1024
        let vite = try DevServer { _, _ in .answerBytes(size) }
        defer { vite.stop() }
        try await relayMachines { _, here, there, _ in
            try await there.start("web", on: vite)
            let sizes = try await withThrowingTaskGroup(of: Int.self) { group in
                for nth in 0 ..< 6 {
                    group.addTask { try await here.visit("web.internal", "/deps/\(nth).js").body.utf8.count }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(sizes == Array(repeating: size, count: 6))
        }
    }

    @Test func `after its Caddy closes the connection, the requests open one new connection`() async throws {
        let vite = try DevServer(named: "web")
        defer { vite.stop() }
        try await relayMachines { _, here, there, caddy in
            try await there.start("web", on: vite)
            #expect(try await here.visit("web.internal", "/a").body == "web /a host=web.internal")
            caddy.closeConnections()
            // A request sent before this node reads the close fails with the old connection.
            #expect(try await eventually(within: 30) {
                try await here.visit("web.internal", "/b").body == "web /b host=web.internal"
            })
            #expect(caddy.connections == 2)
        }
    }

    @Test func `an HMR WebSocket reaches its dev server, and the bytes flow both ways`() async throws {
        let vite = try DevServer()
        defer { vite.stop() }
        try await relayMachines { _, here, there, _ in
            try await there.start("web", on: vite)
            let socket = try await openWebSocket(nodePort: here.port, host: "web.internal")
            defer { socket.close() }
            try await socket.send("ping")
            #expect(await socket.read(until: "ping").hasSuffix("\r\n\r\nping"))
        }
    }

    /// A machine that stalls for 2 s, as a busy one can, misses its own Caddy's answer.
    @Test(arguments: [false, true])
    func `a request and a WebSocket get through when Caddy's admin API misses the first question for the CA root`(
        webSocket: Bool,
    ) async throws {
        let root = try TestCa.shared.get()
        let answer = try JSONEncoder().encode(["root_certificate": root.root])
        let body = try #require(String(bytes: answer, encoding: .utf8))
        let questions = NIOLockedValueBox(0)
        let admin = try DevServer { _ in
            let nth = questions.withLockedValue { $0 += 1; return $0 }
            return nth == 1 ? .hold : .text(body)
        }
        defer { admin.stop() }
        let caddy = try await CaddyStandIn(signedBy: root)
        defer { caddy.stop() }
        let vite = try DevServer(named: "web")
        defer { vite.stop() }
        let setUp = RelaySetUp(
            caddyPort: caddy.port, env: ["DEVSITE_CADDY_ADMIN": "http://127.0.0.1:\(admin.port)"],
        )
        try await relayMachines(setUp) { _, here, there in
            caddy.serve(nodeAt: there.port)
            try await there.start("web", on: vite)
            if webSocket {
                let socket = try await openWebSocket(nodePort: here.port, host: "web.internal")
                defer { socket.close() }
                try await socket.send("ping")
                #expect(await socket.read(until: "ping").hasSuffix("\r\n\r\nping"))
            } else {
                #expect(try await here.visit("web.internal", "/a").body == "web /a host=web.internal")
            }
        }
    }

    @Test func `the body of a POST reaches its dev server whole`() async throws {
        let echo = try DevServer { .text("\($0.head.method.rawValue) \($0.body)") }
        defer { echo.stop() }
        try await relayMachines { _, here, there, _ in
            try await there.start("web", on: echo)
            let sent = String(repeating: "x", count: 200_000)
            let post = BrowserRequest(method: .POST, host: "web.internal", path: "/api", body: sent)
            let answer = try await here.visit(post)
            #expect(answer.status == 200)
            #expect(answer.body == "POST \(sent)")
        }
    }

    /// In a process of its own, as the full queue would hold every other test.
    @Test func `a request gets its answer while blocking calls hold every thread of the global queue`() async {
        await #expect(processExitsWith: .success) {
            let vite = try DevServer(named: "web")
            defer { vite.stop() }
            try await relayMachines { _, here, there, _ in
                try await there.start("web", on: vite)
                let ended = DispatchSemaphore(value: 0)
                // Dispatch gives the global queue 64 threads at most.
                let calls = 200
                for _ in 0 ..< calls {
                    DispatchQueue.global().async { ended.wait() }
                }
                let answer = try await here.visit("web.internal")
                for _ in 0 ..< calls {
                    ended.signal()
                }
                #expect(answer.status == 200)
            }
        }
    }

    @Test func `an answer that takes 12 s comes through, also on a connection that an earlier request opened`(
    ) async throws {
        let vite = try DevServer { $0.head.uri == "/slow" ? .hold : .answer }
        defer { vite.stop() }
        try await relayMachines { _, here, there, _ in
            try await there.start("web", on: vite)
            #expect(try await here.visit("web.internal").status == 200)
            let slow = Task { try await here.visit("web.internal", "/slow") }
            await vite.expectHolding(1, while: slow)
            // Past two silence limits of 5 s, after which a machine that answers no PING counts as gone.
            try await Task.sleep(for: .seconds(12))
            vite.release()
            #expect(try await slow.value.body == "ok")
        }
    }

    /// The phone reaches every machine's projects through this machine.
    @Test func `this machine's Caddy may sign a certificate for it, live or not`() async throws {
        try await relayMachines { _, here, there, _ in
            try await there.start("web", StartBody(port: 1001))
            #expect(try await here.ask(.GET, "/tls-allowed?domain=web.internal").status == 200)
            #expect(try await here.ask(.GET, "/tls-allowed?domain=nope.internal").status == 403)
        }
    }

    @Test func `a relayed request is never relayed again, so two nodes never send one back and forth`() async throws {
        let vite = try DevServer(named: "web")
        defer { vite.stop() }
        try await relayMachines { _, here, there, _ in
            try await here.start("web", on: vite)
            let answer = try await there.visit(BrowserRequest(host: "web.internal", headers: [relayedHeader: "1"]))
            #expect(answer.status == 404)
            #expect(!answer.body.contains("web /"))
        }
    }
}

struct ANameLiveOnNoMachine {
    @Test func `the offline page shows where it last ran on the other machine`() async throws {
        let agent = try await StartedByAgent()
        let gone = try ClosedPort()
        try await relayMachines { _, here, there, _ in
            try await there.start("web", StartBody(
                port: gone.port, folder: "\(there.home.path)/Projects/acme-web", project: "@acme/web", pid: agent.pid,
            ))
            #expect(try await there.findsStopped("web"))
            let page = try await here.visit("web.internal")
            #expect(page.status == 503)
            #expect(page.body.contains("<dt>last ran in</dt><dd>~/Projects/acme-web</dd>"))
            let startLine = agent.startLine.replacing("&", with: "&#38;")
            #expect(page.body.contains("<dt>started with</dt><dd>\(startLine)</dd>"))
            #expect(page.body.contains("<dt>on</dt><dd>Mac mini</dd>"))
            #expect(page.body.contains("<dt>live</dt><dd>no</dd>"))
            #expect(page.body.contains("<span>@acme/web</span>"))
        }
        withExtendedLifetime(agent) {}
    }

    @Test func `two questions from this machine within 60 s ask the other machine's Tailscale once who calls`(
    ) async throws {
        try await hereAndThere { machines in
            let (here, there) = try await machines.startBoth()
            for _ in 0 ..< 2 {
                #expect(try await here.visit("nope.internal").status == 404)
            }
            #expect(machines.tailnet.whoisCalls(of: there.peer.ip) == [here.peer.ip])
        }
    }
}
