// A browser's requests to a node for the projects of its own machine: the dev server's answer, or the offline page.
@testable import DevsiteNode
import DevsiteNodeApi
import Foundation
import NIOHTTP1
import Testing

struct ALiveProject {
    @Test func `it answers at both names`() async throws {
        let node = try TestNode()
        let vite = try DevServer(named: "web")
        defer { node.stop(); vite.stop() }
        #expect(try await node.start("web", on: vite).status == 200)
        let internalName = try await node.visit("web.internal", "/src/main.ts")
        #expect(internalName.status == 200)
        #expect(internalName.body == "web /src/main.ts host=web.internal")
        #expect(try await node.visit("web.localhost:443").body == "web / host=web.localhost:443")
    }

    @Test func `several run at once, each on its own port`() async throws {
        let node = try TestNode()
        let (web, api) = try (DevServer(named: "web"), DevServer(named: "api"))
        defer { node.stop(); web.stop(); api.stop() }
        try await node.start("web", on: web)
        try await node.start("api", on: api)
        #expect(try await node.visit("web.internal").body.hasPrefix("web "))
        #expect(try await node.visit("api.internal").body.hasPrefix("api "))
    }

    @Test func `an HMR WebSocket reaches the dev server, and its bytes flow both ways`() async throws {
        let node = try TestNode()
        let vite = try DevServer()
        defer { node.stop(); vite.stop() }
        try await node.start("web", on: vite)
        let socket = try await openWebSocket(nodePort: node.port, host: "web.internal")
        defer { socket.close() }
        try await socket.send("ping")
        #expect(await socket.read(until: "ping").hasSuffix("\r\n\r\nping"))
    }

    @Test func `two requests sent at once on one connection get their answers in order`() async throws {
        let node = try TestNode()
        let vite = try DevServer(named: "web")
        defer { node.stop(); vite.stop() }
        try await node.start("web", on: vite)
        let connection = try await RawConnection(nodePort: node.port)
        defer { connection.close() }
        let request = { (path: String) in "GET \(path) HTTP/1.1\r\nHost: web.internal\r\n\r\n" }
        try await connection.send(request("/a") + request("/b"))
        let got = await connection.read(until: "web /b")
        let (first, second) = (got.firstRange(of: "web /a"), got.firstRange(of: "web /b"))
        #expect(try #require(first).lowerBound < #require(second).lowerBound)
    }

    @Test func `a browser that drops a request before the dev server answers leaves the project live`() async throws {
        let node = try TestNode()
        // A dev server still busy with the request, as Vite is while it transforms a module.
        let vite = try DevServer { _, _ in .hold }
        defer { node.stop(); vite.stop() }
        try await node.start("web", on: vite)
        let browser = try await RawConnection.get("/", host: "web.internal", nodePort: node.port)
        await vite.expectHolding(1, while: browser)
        browser.close()
        #expect(await eventually(within: 60) { vite.counts.withLockedValue(\.closed) >= 1 })
        #expect(try await node.status().projects["web"]?.live == true)
    }

    @Test func `a dev server that stops in the middle of an answer leaves the node running`() async throws {
        let node = try TestNode()
        let vite = try DevServer { _, _ in .cut }
        defer { node.stop(); vite.stop() }
        try await node.start("web", on: vite)
        let browser = try await RawConnection.get("/", host: "web.internal", nodePort: node.port)
        // The node closes the browser's connection, so the browser never takes the part for the whole.
        #expect(await browser.readToEnd().hasSuffix("partial"))
        #expect(try await node.status().projects["web"] != nil)
    }

    @Test func `an upgrade request for a host that is no project gets a 503, and no answer of the API`() async throws {
        let node = try TestNode()
        defer { node.stop() }
        let socket = try await RawConnection.upgrade(host: "127.0.0.1:\(node.port)", nodePort: node.port)
        defer { socket.close() }
        #expect(await socket.read(until: "\r\n\r\n").hasPrefix("HTTP/1.1 503"))
    }
}

struct TheOfflinePage {
    @Test func `a stopped project shows where it last ran, and that it is not live`() async throws {
        let node = try TestNode()
        let vite = try DevServer()
        defer { node.stop(); vite.stop() }
        try await node.start("web", StartBody(port: vite.port, project: "@acme/web"))
        try await node.stop("web", port: vite.port)
        let page = try await node.visit("web.localhost")
        #expect(page.status == 503)
        #expect(page.headers.first(name: "content-type") == "text/html; charset=utf-8")
        #expect(page.headers.first(name: "cache-control") == "no-store")
        #expect(page.body.contains(#"dev server for <em class="host">web.localhost</em> is not running"#))
        #expect(page.body.contains("<dt>last ran in</dt><dd>/Users/me/Projects/web</dd>"))
        #expect(page.body.contains("<dt>live</dt><dd>no</dd>"))
        // The page's script writes it in the viewer's local time.
        let lastUsed = /<dt>last used<\/dt><dd><time datetime="[\d-]+T[\d:]+Z">/
        #expect(page.body.firstMatch(of: lastUsed) != nil)
        #expect(page.body.contains("<span>@acme/web</span>"))
        #expect(!page.body.contains("started with"))
        #expect(!page.body.contains("__"))
    }

    @Test func `it shows the command that last started the dev server, in its folder`() async throws {
        let node = try TestNode()
        defer { node.stop() }
        let (vite, agent) = try await (DevServer(), StartedByAgent())
        try await node.start("web", StartBody(port: vite.port, pid: agent.pid))
        await vite.end()
        let startLine = agent.startLine.replacing("&", with: "&#38;")
        let shown = "<dt>started with</dt><dd>\(startLine)</dd>"
        #expect(try await eventually(within: 30) { try await node.visit("web.localhost").body.contains(shown) })
        let command = try await node.status().projects["web"]?.startCommand
        #expect(command == StartCommand(cwd: agent.dir, command: "bun run dev"))
        let saved = try node.savedState().replacing(#"\/"#, with: "/")
        #expect(saved.contains(#""command" : "bun run dev""#))
        #expect(saved.contains(#""cwd" : "\#(agent.dir)""#))
        withExtendedLifetime(agent) {}
    }

    @Test func `a dev server that died with no stop: the next request shows it, and the project is not live`(
    ) async throws {
        let node = try TestNode()
        defer { node.stop() }
        let vite = try DevServer()
        try await node.start("web", on: vite)
        await vite.end()
        var page = try await node.visit("web.localhost")
        // On a busy machine the check's 300 ms can end before the refusal is read: the dev server then counts as busy, with a 502.
        _ = try await eventually(within: 30) {
            page = try await node.visit("web.localhost")
            return page.status != 502
        }
        #expect(page.status == 503)
        #expect(page.body.contains("<dt>live</dt><dd>no</dd>"))
        #expect(try await node.status().projects["web"]?.live == false)
    }

    @Test func `a name no project used on this machine gets a 404 that says so`() async throws {
        let node = try TestNode()
        defer { node.stop() }
        let page = try await node.visit("nope.localhost")
        #expect(page.status == 404)
        #expect(page.body.contains(#"No project named <em class="host">nope</em> has run on this machine."#))
    }

    /// A test node reads no tailnet, as before Tailscale connects.
    @Test func `with no list of the other machines, a .internal name not live here: devsite cannot look for it yet`(
    ) async throws {
        let node = try TestNode()
        defer { node.stop() }
        try await node.start("web", StartBody(port: 1001))
        try await node.stop("web", port: 1001)
        let heading = { (host: String) in
            #"devsite cannot look for <em class="host">\#(host)</em> on your other machines yet"#
        }
        let never = try await node.visit("nope.internal")
        #expect(never.status == 503)
        #expect(never.body.contains(heading("nope.internal")))
        #expect(never.body.contains("<p>Tailscale is not connected.</p>"))
        #expect(!never.body.contains("No project named"))
        let ran = try await node.visit("web.internal")
        #expect(ran.status == 503)
        #expect(ran.body.contains(heading("web.internal")))
        #expect(ran.body.contains("<p>Tailscale is not connected.</p>"))
        #expect(ran.body.contains("<dt>last ran in</dt><dd>/Users/me/Projects/web</dd>"))
        #expect(!ran.body.contains("__"))
    }
}
