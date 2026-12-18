// A machine whose node is stopped passes a request to the main machine (#110): two real Caddys run devsite's route on scratch ports, a DNS server on loopback stands in for Tailscale's, and the main machine's node runs `web` on a stand-in dev server.
@testable import DevsiteCaddy
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import Testing

/// The requests a dev server got: method, Host, and body.
private final class Seen: Sendable {
    private let requests = NIOLockedValueBox<[String]>([])

    var all: [String] {
        requests.withLockedValue { $0 }
    }

    /// A dev server that records each request and answers `main` after delay.
    func devServer(delay: TimeAmount = .zero) throws -> DevServer {
        try DevServer(delay: delay) { [requests] request in
            let host = request.head.headers.first(name: "host") ?? ""
            requests.withLockedValue { $0.append("\(request.head.method.rawValue) \(host) \(request.body)") }
            return .text("main")
        }
    }
}

/// The main machine: its node runs `web` on the dev server, behind its Caddy, which the DNS stand-in names for every name. dns nil: one that answers.
private func mainMachine(
    devServer: DevServer, storage: String? = nil,
    _ test: (_ caddys: Caddys, _ main: RealCaddy, _ dns: String) async throws -> Void,
) async throws {
    try await TestMachines.run(route: []) { machines in
        machines.add(here)
        let node = try await machines.startQuiet(here)
        try await node.start("web", on: devServer)
        try await Caddys.run { caddys in
            let dns = try await caddys.dns()
            let port = try ClosedPort().port
            let main = try await caddys.start(
                CaddySetUp(node: node.port, main: port, dns: dns, port: port, storage: storage),
            )
            try await test(caddys, main, dns)
        }
    }
}

/// The old main machine, whose node is stopped, and the main machine.
private func oldAndMain(
    devServer: DevServer, _ test: (_ old: RealCaddy, _ main: RealCaddy) async throws -> Void,
) async throws {
    try await mainMachine(devServer: devServer) { caddys, main, dns in
        let old = try await caddys.start(CaddySetUp(node: ClosedPort().port, main: main.port, dns: dns))
        try await test(old, main)
    }
}

/// The answer's status, body, and the headers devsite's route sets.
private struct CaddyAnswer: Equatable {
    let status: Int
    let connection: String?
    let altSvc: String?
    let body: String

    init(_ answer: Answer) {
        status = answer.status
        connection = answer.headers.first(name: "connection")
        altSvc = answer.headers.first(name: "alt-svc")
        body = answer.body
    }

    init(status: Int, connection: String?, altSvc: String?, body: String) {
        self.status = status
        self.connection = connection
        self.altSvc = altSvc
        self.body = body
    }

    /// The "node not running" page, after which the browser connects again.
    static let page = CaddyAnswer(status: 502, connection: "close", altSvc: "clear", body: downPage)
}

/// Run apart from the other node tests (scripts/test): each starts Caddy processes, which on GitHub's runner left the nodes too little time.
struct RealCaddyPass {
    @Test func `a request goes to the main machine with its body and host, and the connection stays open`(
    ) async throws {
        let seen = Seen()
        try await oldAndMain(devServer: seen.devServer()) { old, _ in
            let answer = try await old.visit(BrowserRequest(method: .POST, host: "web.internal", body: "hello"))
            #expect(CaddyAnswer(answer) == CaddyAnswer(status: 200, connection: nil, altSvc: "clear", body: "main"))
            #expect(seen.all == ["POST web.internal hello"])
        }
    }

    @Test func `a request another machine's node relayed gets the page`() async throws {
        let seen = Seen()
        try await oldAndMain(devServer: seen.devServer()) { old, _ in
            var request = BrowserRequest(host: "web.internal")
            request.headers.add(name: "devsite-relayed", value: "1")
            let answer = try await old.visit(request)
            #expect(CaddyAnswer(answer) == .page)
            #expect(seen.all.isEmpty)
        }
    }

    @Test func `the main machine's Caddy refuses the connection: the page`() async throws {
        try await oldAndMain(devServer: Seen().devServer()) { old, main in
            main.stop()
            let answer = try await old.visit("web.internal")
            #expect(CaddyAnswer(answer) == .page)
        }
    }

    @Test func `when Tailscale's DNS names this machine itself, or gives no answer: the page`() async throws {
        try await Caddys.run { caddys in
            let dns = try await caddys.dns()
            let port = try ClosedPort().port
            let itself = try await caddys.start(CaddySetUp(node: ClosedPort().port, main: port, dns: dns, port: port))
            let answer = try await itself.visit("web.internal")
            #expect(CaddyAnswer(answer) == .page)
            let noDnsPort = try ClosedPort().port
            let noDns = try await caddys.start(
                CaddySetUp(
                    node: ClosedPort().port,
                    main: noDnsPort,
                    dns: "127.0.0.1:\(ClosedPort().port)",
                    port: noDnsPort,
                ),
            )
            let noDnsAnswer = try await noDns.visit("web.internal")
            #expect(CaddyAnswer(noDnsAnswer) == .page)
        }
    }

    @Test func `a *.localhost name belongs to this machine: the page`() async throws {
        let seen = Seen()
        try await oldAndMain(devServer: seen.devServer()) { old, _ in
            let answer = try await old.visit("web.localhost")
            #expect(CaddyAnswer(answer) == .page)
            #expect(seen.all.isEmpty)
        }
    }

    @Test func `a request that says it was passed is not passed again`() async throws {
        let seen = Seen()
        try await oldAndMain(devServer: seen.devServer()) { old, _ in
            var request = BrowserRequest(host: "web.internal")
            request.headers.add(name: "devsite-pass", value: "passed")
            let answer = try await old.visit(request)
            #expect(CaddyAnswer(answer) == .page)
            #expect(seen.all.isEmpty)
        }
    }

    @Test func `a WebSocket opens through the main machine`() async throws {
        let devServer = try DevServer()
        try await oldAndMain(devServer: devServer) { old, _ in
            let socket = try await old.rawConnection(name: "web.internal")
            defer { socket.close() }
            try await socket
                .send("GET /hmr HTTP/1.1\r\nHost: web.internal\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
            #expect(await socket.read(until: "\r\n\r\n").hasPrefix("HTTP/1.1 101"))
            try await socket.send("ping")
            #expect(await socket.read(until: "ping").hasSuffix("ping"))
        }
    }

    @Test func `a main machine that accepts the connection and then says nothing: the page after 1.5 s`() async throws {
        let silent = try await silentCaddy()
        defer { silent.close(promise: nil) }
        try await Caddys.run { caddys in
            let main = try #require(silent.localAddress?.port)
            let old = try await caddys.start(CaddySetUp(node: ClosedPort().port, main: main, dns: caddys.dns()))
            let start = Date()
            let answer = try await old.visit("web.internal")
            #expect(CaddyAnswer(answer) == .page)
            #expect((1.4 ..< 4).contains(Date().timeIntervalSince(start)))
        }
    }

    @Test func `a node that dies while it answers: the request is not sent a second time`() async throws {
        let seen = Seen()
        let dying = try DevServer { _ in .close }
        defer { dying.stop() }
        try await mainMachine(devServer: seen.devServer()) { caddys, main, dns in
            let old = try await caddys.start(CaddySetUp(node: dying.port, main: main.port, dns: dns))
            let answer = try await old.visit(BrowserRequest(method: .POST, host: "web.internal", body: "pay"))
            #expect(CaddyAnswer(answer) == .page)
            #expect(seen.all.isEmpty)
        }
    }

    @Test func `an answer that takes 12 s comes through, as with no pass`() async throws {
        try await oldAndMain(devServer: Seen().devServer(delay: .seconds(12))) { old, _ in
            let answer = try await old.visit("web.internal")
            #expect(answer.status == 200)
            #expect(answer.body == "main")
        }
    }

    /// Every machine serves from one CA root (#104), so the old main machine's Caddy checks the main machine's certificate against that root; the system's trust store holds it on a real machine.
    @Test func `a main machine certificate from the shared CA root passes; one from another root gets the page`(
    ) async throws {
        let seen = Seen()
        let shared = try ScratchDir()
        try await mainMachine(devServer: seen.devServer(), storage: shared.path) { caddys, main, dns in
            let root = rootCrt(in: shared.path)
            let trusting = try await caddys.start(
                CaddySetUp(node: ClosedPort().port, main: main.port, dns: dns, trust: root),
            )
            let trusted = try await trusting.visit("web.internal")
            #expect(trusted.body == "main")

            let other = try ScratchDir()
            try TestCa.other.get().root.write(toFile: "\(other.path)/root.crt", atomically: true, encoding: .utf8)
            let untrusting = try await caddys.start(
                CaddySetUp(node: ClosedPort().port, main: main.port, dns: dns, trust: "\(other.path)/root.crt"),
            )
            let answer = try await untrusting.visit("web.internal")
            #expect(CaddyAnswer(answer) == .page)
            #expect(seen.all.count == 1)
        }
    }

    /// Go's resolver, which Caddy uses, tries each nameserver of /etc/resolv.conf `attempts` times (2 when unset), `timeout` seconds each (5 when unset), and Caddy sends every try to its one resolver.
    @Test func `a DNS server that never replies: the page after 10 s for each nameserver of /etc/resolv.conf`(
    ) async throws {
        let conf = (try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8)) ?? ""
        let lines = conf.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace) }
        let nameservers = max(1, lines.count { $0.first == "nameserver" })
        func option(_ name: String, unset: Int) -> Int {
            let words = lines.filter { $0.first == "options" }.flatMap(\.self)
            let value = words.last { $0.hasPrefix("\(name):") }.flatMap { Int($0.dropFirst(name.count + 1)) }
            return max(1, value ?? unset)
        }
        let expected = Double(nameservers * option("attempts", unset: 2) * option("timeout", unset: 5))
        try await Caddys.run { caddys in
            let dns = try await caddys.silentDns()
            let old = try await caddys.start(CaddySetUp(node: ClosedPort().port, main: ClosedPort().port, dns: dns))
            let start = Date()
            let answer = try await old.visit("web.internal")
            #expect(CaddyAnswer(answer) == .page)
            #expect((expected - 0.5 ..< expected + 2).contains(Date().timeIntervalSince(start)))
        }
    }
}
