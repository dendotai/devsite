// The node's API on 127.0.0.1, as the Vite plugin, `init`, `doctor`, and Caddy call it.
import DevsiteMachine
@testable import DevsiteNode
import DevsiteNodeApi
import Foundation
import NIOHTTP1
import Testing

struct StartOfAProject {
    @Test func `one with no port is refused, and changes nothing`() async throws {
        let node = try TestNode()
        defer { node.stop() }
        #expect(try await node.ask(.PUT, "/projects/web", body: "{}").status == 400)
        #expect(try await node.status().projects.isEmpty)
    }

    @Test func `it is in the state file with its moment, and the project opens after a restart of the node`(
    ) async throws {
        let vite = try DevServer(named: "web")
        defer { vite.stop() }
        try await TestMachines.run(route: []) { machines in
            machines.add(macBook)
            var setUp = MachineSetUp.withNoSecret
            setUp.home = ScratchHome()
            let before = try await machines.start(macBook, setUp)
            try await before.start("web", StartBody(port: vite.port, devsiteVersion: "1.2.3"))
            let saved = try #require(setUp.home.savedProjects()["web"])
            #expect(saved["port"] as? Int == vite.port)
            #expect(saved["folder"] as? String == "/Users/me/Projects/web")
            #expect(saved["live"] as? Bool == true)
            #expect(saved["devsiteVersion"] as? String == "1.2.3")
            // The moment of the start, so two machines' runs on one day have an order.
            let lastUsed = try #require(saved["lastUsed"] as? String)
            #expect(lastUsed.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ/) != nil)
            let moment = try Date(lastUsed, strategy: .iso8601)
            #expect(abs(moment.timeIntervalSinceNow) < 600)

            try await machines.stop(before)
            let after = try await machines.start(macBook, setUp)
            #expect(try await after.visit("web.internal").body == "web / host=web.internal")
        }
    }
}

struct TheStatus {
    @Test func `it names the node's devsite version`() async throws {
        let node = try TestNode()
        defer { node.stop() }
        #expect(try await node.status().version == devsiteVersion)
    }

    @Test func `it asks each live project's dev server, so a dead one reads as not live`() async throws {
        let node = try TestNode()
        defer { node.stop() }
        let vite = try DevServer()
        try await node.start("web", on: vite)
        #expect(try await node.status().projects["web"]?.live == true)
        await vite.end()
        // On a busy machine the check's 300 ms can end before the refusal is read, and the next one asks again.
        #expect(try await eventually(within: 30) { try await node.status().projects["web"]?.live == false })
    }
}

struct WhoTheApiAnswers {
    @Test func `a web page that rebinds its name to the node's address gets no answer`() async throws {
        let node = try TestNode()
        defer { node.stop() }
        #expect(try await node.visit("evil.example.com", "/status").status == 421)
    }

    @Test func `a web page's cross-site POST cannot mark a project not live`() async throws {
        let node = try TestNode()
        let vite = try DevServer()
        defer { node.stop(); vite.stop() }
        try await node.start("web", on: vite)
        let answer = try await node.visit(BrowserRequest(
            method: .POST, host: "127.0.0.1:\(node.port)", path: "/projects/web/stop",
            headers: ["origin": "https://example.com", "content-type": "text/plain"],
            body: #"{"port":\#(vite.port)}"#,
        ))
        #expect(answer.status == 421)
        #expect(try await node.status().projects["web"]?.live == true)
    }

    @Test func `it lets Caddy sign a certificate only for a name the node knows`() async throws {
        let node = try TestNode()
        let vite = try DevServer()
        defer { node.stop(); vite.stop() }
        try await node.start("web", on: vite)
        for (domain, status) in [
            ("web.internal", 200), ("web.localhost", 200), ("evil.internal", 403), ("web.example.com", 403),
        ] {
            #expect(try await node.ask(.GET, "/tls-allowed?domain=\(domain)").status == status, "\(domain)")
        }
    }
}

struct TheUpdater {
    private let log = NSTemporaryDirectory() + "devsite-updater-\(UUID().uuidString).log"

    private func text() throws -> String {
        try String(contentsOfFile: log, encoding: .utf8)
    }

    /// Runs the test on a node whose updater writes each call to `log`.
    private func withUpdater(_ test: (TestMachine) async throws -> Void) async throws {
        defer { try? FileManager.default.removeItem(atPath: log) }
        let file = log
        try await TestMachines.run(route: []) { machines in
            machines.add(macBook)
            var setUp = MachineSetUp.withNoSecret
            setUp.makeUpdater = { _, _ in RecordingUpdater(log: file) }
            try await test(machines.start(macBook, setUp))
        }
    }

    @Test func `the node starts it once`() async throws {
        try await withUpdater { _ in
            let calls = try text()
            #expect(calls == "start\n")
        }
    }

    /// The updater runs its checks in order, so the newer project's check, recorded last, shows that the earlier ones recorded none.
    @Test func `only a project with a newer devsite starts a check, and its answer names the node's version`(
    ) async throws {
        try await withUpdater { node in
            for version in [devsiteVersion, "", "0.0.0-beta"] {
                let answer = try await node.start("web", StartBody(port: 1001, devsiteVersion: version))
                #expect(answer.headers.first(name: updateHeader) == nil, "\(version)")
            }
            let answer = try await node.start("web", StartBody(port: 1001, devsiteVersion: "99.0.0"))
            #expect(answer.headers.first(name: updateHeader) == devsiteVersion)
            #expect(try await eventually(within: 60) { try text() != "start\n" })
            #expect(try text() == "start\ncheck\n")
        }
    }

    @Test func `with none, the answer to a newer project says no update`() async throws {
        let node = try TestNode()
        defer { node.stop() }
        let answer = try await node.start("web", StartBody(port: 1001, devsiteVersion: "99.0.0"))
        #expect(answer.status == 200)
        #expect(answer.headers.first(name: updateHeader) == nil)
    }
}
