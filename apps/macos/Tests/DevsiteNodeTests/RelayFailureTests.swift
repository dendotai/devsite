// What a request for a name live on the other machine gets when that machine does not answer, and what the node's log says.
import DevsiteNodeApi
@testable import DevsitePeers
import Foundation
import NIOCore
import Testing

struct AMachineWhoseCaddyDoesNotAnswer {
    private let vite: DevServer

    init() throws {
        vite = try DevServer(named: "web")
    }

    @Test func `a certificate from another CA root gets no request: the answer names the machine and the fix`(
    ) async throws {
        try await relayMachines(signedBy: TestCa.other.get(), follows: false) { _, here, there, _ in
            try await there.start("web", on: vite)
            let answer = try await here.visit("web.internal")
            #expect(answer.status == 502)
            #expect(answer.body.contains("Mac mini"))
            #expect(answer.body.contains("devsite ca export"))
            #expect(!answer.body.contains("web /"))
        }
    }

    @Test func `nothing listens there: the answer names the machine and the address asked`() async throws {
        let closed = try ClosedPort()
        try await relayMachines(RelaySetUp(caddyPort: closed.port)) { _, here, there in
            try await there.start("web", on: vite)
            let answer = try await here.visit("web.internal")
            #expect(answer.status == 502)
            let text = "web.internal runs on Mac mini, and its Caddy does not answer at 127.0.0.1:\(closed.port)."
            #expect(answer.body.contains(text))
        }
    }

    @Test func `it takes the connection and then says nothing: the answer names the machine after 2.5 s`(
    ) async throws {
        let silent = try await silentCaddy()
        defer { silent.close(promise: nil) }
        let port = try #require(silent.localAddress?.port)
        try await relayMachines(RelaySetUp(caddyPort: port)) { _, here, there in
            try await there.start("web", on: vite)
            let asked = ContinuousClock.now
            let answer = try await here.visit("web.internal")
            let waited = ContinuousClock.now - asked
            #expect(waited > .seconds(2.4))
            // A busy machine adds to it; a limit that is gone or far longer does not pass.
            #expect(waited < .seconds(20))
            #expect(answer.status == 502)
            #expect(answer.body.contains("its Caddy does not answer at 127.0.0.1:\(port)."))
        }
    }
}

struct AMachineThatIsGoneWhileARequestWaits {
    @Test func `it crashes or loses its network: the request ends, and the next one reaches it once it is back`(
    ) async throws {
        let vite = try DevServer { $0.head.uri == "/slow" ? .hold : .answer }
        defer { vite.stop() }
        let caddy = try await CaddyStandIn(signedBy: TestCa.shared.get())
        defer { caddy.stop() }
        let network = try await NetworkStandIn(to: caddy.port)
        defer { network.stop() }
        try await relayMachines(RelaySetUp(caddyPort: network.port)) { _, here, there in
            caddy.serve(nodeAt: there.port)
            try await there.start("web", on: vite)
            // A build longer than two silence limits: the machine still answers the PING.
            let built = Task { try await here.visit("web.internal", "/slow") }
            await vite.expectHolding(1, while: built)
            try await Task.sleep(for: .seconds(11))
            vite.release()
            #expect(try await built.value.body == "ok")

            let waiting = Task { try await here.visit("web.internal", "/slow") }
            await vite.expectHolding(1, while: waiting)
            network.loseOpenConnections()
            let lost = ContinuousClock.now
            let answer = try await waiting.value
            // Two silence limits of 5 s, and the time a busy machine adds.
            #expect(ContinuousClock.now - lost < .seconds(30))
            #expect(answer.status == 502)
            let text = "web.internal runs on Mac mini, and its Caddy does not answer at 127.0.0.1:\(network.port)."
            #expect(answer.body.contains(text))
            #expect(try await here.visit("web.internal").status == 200)
        }
    }

    @Test func `it goes to sleep: the request ends at once with the page that names the machine`() async throws {
        let vite = try DevServer.failing()
        defer { vite.stop() }
        try await relayMachines(signedBy: TestCa.shared.get(), follows: true) { machines, here, there, _ in
            try await there.start("web", on: vite)
            let waiting = Task { try await here.visit("web.internal", "/wait") }
            await vite.expectHolding(1, while: waiting)
            try await machines.sleep(there)
            let answer = try await waiting.value
            #expect(answer.status == 502)
            #expect(answer.body
                == "devsite: web.internal runs on Mac mini, which went to sleep or stopped its devsite node.\n")
        }
    }
}

/// Each test runs in a process of its own, as the log is the process's stderr.
struct TheLogLineOfTheFirstOfflinePage {
    private func log(of result: ExitTest.Result?) throws -> String {
        let bytes = try #require(result).standardErrorContent
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    @Test func `it says the other machine does not have the name live`() async throws {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            let gone = try ClosedPort()
            try await hereAndThere { machines in
                let (here, there) = try await machines.startBoth()
                try await there.start("web", StartBody(port: gone.port))
                #expect(try await there.findsStopped("web"))
                #expect(try await here.visit("web.internal").status == 503)
            }
        }
        let line = "503 offline page for / at web.internal (Mac mini does not have web live); "
            + "the next ones are not logged until web is live\n"
        #expect(try log(of: result).contains(line))
    }

    @Test func `it says the other machine's node did not take the call`() async throws {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            try await hereAndThere { machines in
                let (here, there) = try await machines.startBoth()
                try await machines.kill(there)
                #expect(try await here.visit("web.internal").status == 404)
            }
        }
        let line = "404 offline page for / at web.internal (Mac mini refused the call); "
            + "the next ones are not logged until web is live\n"
        #expect(try log(of: result).contains(line))
    }
}
