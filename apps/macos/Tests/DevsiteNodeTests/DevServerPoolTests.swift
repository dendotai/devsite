// The node's connections to each dev server (#239): at most 32 at once, reused, and a failed request that leaves a running dev server live (#233, #240).
@testable import DevsiteForwarding
@testable import DevsiteNode
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import Testing

/// Requests spread over connections to the node, as Caddy sends a page's module burst with at most 100 of them. As Caddy does, each connection stays open after its last answer: one that closes as the answer's last byte comes reads as a browser that left, and costs the dev server's connection.
private func burst(_ count: Int, to nodePort: Int, host: String, connections: Int = 100) async throws -> [Int] {
    let browsers = NIOLockedValueBox<[Browser]>([])
    defer { browsers.withLockedValue { $0 }.forEach { $0.close() } }
    return try await withThrowingTaskGroup(of: [Int].self) { group in
        for lane in 0 ..< connections {
            let share = count / connections + (lane < count % connections ? 1 : 0)
            guard share > 0 else { continue }
            group.addTask {
                let browser = try await Browser(nodePort: nodePort)
                browsers.withLockedValue { $0.append(browser) }
                var statuses: [Int] = []
                for _ in 0 ..< share {
                    try await statuses.append(browser.get(host: host).status)
                }
                return statuses
            }
        }
        return try await group.reduce(into: []) { $0 += $1 }
    }
}

@Test func `a burst of 268 requests passes, and the dev server never holds more than 32 connections`() async throws {
    let node = try TestNode()
    let vite = try DevServer(delay: .milliseconds(10))
    defer { node.stop(); vite.stop() }
    try node.register("web", port: vite.port)
    let statuses = try await burst(268, to: node.port, host: "web.localhost")
    #expect(statuses.count == 268)
    #expect(statuses.allSatisfy { $0 == 200 })
    let counts = vite.counts.withLockedValue { $0 }
    #expect(counts.maxOpen <= maxDevServerConnections)
    #expect(counts.opened <= maxDevServerConnections)
}

@Test func `a burst of 700 requests with a 2 MB answer every 50th passes, on connections reused after a large answer`(
) async throws {
    let node = try TestNode()
    let served = NIOLockedValueBox(0)
    // The stand-in never closes an idle connection, so an answer the node stops reading never comes.
    let vite = try DevServer { _, _ in
        served.withLockedValue { $0 += 1
            return $0
        } % 50 == 0 ? .answerBytes(2 << 20) : .answer
    }
    defer { node.stop(); vite.stop() }
    try node.register("web", port: vite.port)
    let nodePort = node.port
    // A lost read shows in some bursts only, as it needs a browser that takes bytes slower than the answer comes.
    for _ in 0 ..< 5 {
        let statuses = NIOLockedValueBox<[Int]?>(nil)
        Task {
            let answered = await (try? burst(700, to: nodePort, host: "web.localhost")) ?? []
            statuses.withLockedValue { $0 = answered }
        }
        try #require(await eventually(within: 180) { statuses.withLockedValue { $0 } != nil })
        let answered = statuses.withLockedValue { $0 } ?? []
        #expect(answered.count == 700)
        #expect(answered.allSatisfy { $0 == 200 })
    }
}

@Test func `a project answers while every connection to another project's dev server is busy`() async throws {
    let node = try TestNode()
    let slow = try DevServer { _, _ in .hold }
    let fast = try DevServer()
    defer { node.stop(); slow.stop(); fast.stop() }
    try node.register("slow", port: slow.port)
    try node.register("fast", port: fast.port)
    let nodePort = node.port
    let waiting = Task { try await burst(40, to: nodePort, host: "slow.localhost", connections: 40) }
    #expect(await eventually(within: 180) { slow.heldCount == maxDevServerConnections })
    let browser = try await Browser(nodePort: node.port)
    defer { browser.close() }
    #expect(try await browser.get(host: "fast.localhost").status == 200)
    // The 8 requests past the cap wait in the node, never in the dev server's listen queue.
    #expect(slow.counts.withLockedValue(\.maxOpen) == maxDevServerConnections)
    while slow.counts.withLockedValue(\.methods.count) < 40 {
        slow.release()
        try await Task.sleep(for: .milliseconds(20))
    }
    slow.release()
    #expect(try await waiting.value.allSatisfy { $0 == 200 })
}

@Test func `open HMR WebSockets take none of the 32 connections`() async throws {
    let node = try TestNode()
    let vite = try DevServer()
    defer { node.stop(); vite.stop() }
    try node.register("web", port: vite.port)
    var sockets: [Channel] = []
    for _ in 0 ..< 34 {
        try await sockets.append(openWebSocket(nodePort: node.port, host: "web.localhost"))
    }
    defer { sockets.forEach { $0.close(promise: nil) } }
    #expect(try await burst(64, to: node.port, host: "web.localhost", connections: 64).allSatisfy { $0 == 200 })
    #expect(vite.counts.withLockedValue(\.upgrades) == 34)
}

@Test func `a request the dev server drops gets a 502, and the project stays live`() async throws {
    let node = try TestNode()
    let first = NIOLockedValueBox(true)
    let vite = try DevServer { _, _ in first.withLockedValue { first in
        defer { first = false }; return first ? .close : .answer
    } }
    defer { node.stop(); vite.stop() }
    try node.register("web", port: vite.port)
    let browser = try await Browser(nodePort: node.port)
    defer { browser.close() }
    let dropped = try await browser.get(host: "web.localhost")
    #expect(dropped.status == 502)
    #expect(dropped.body.contains("web.localhost"))
    #expect(try node.isLive("web"))
    #expect(try await browser.get(host: "web.localhost").status == 200)
}

@Test func `a gone dev server marks the project not live, and the request gets the offline page`() async throws {
    let node = try TestNode()
    let gone = try ClosedPort()
    defer { node.stop(); withExtendedLifetime(gone) {} }
    try node.register("web", port: gone.port)
    let browser = try await Browser(nodePort: node.port)
    defer { browser.close() }
    let answer = try await browser.get(host: "web.localhost")
    #expect(answer.status == 503)
    #expect(answer.body.contains("<html"))
    #expect(try !node.isLive("web"))
}

@Test func `a dev server too busy to take a connection gets a 502, and the project stays live`() async throws {
    let node = try TestNode()
    let busy = try FullPort()
    defer { node.stop(); withExtendedLifetime(busy) {} }
    try node.register("web", port: busy.port)
    let browser = try await Browser(nodePort: node.port)
    defer { browser.close() }
    let answer = try await browser.get(host: "web.localhost")
    #expect(answer.status == 502)
    #expect(try node.isLive("web"))
}

@Test func `a dev server that never answers a connect gets a 502, and the project stays live`() async throws {
    let node = try TestNode()
    let silent = try SilentPort()
    defer { node.stop(); withExtendedLifetime(silent) {} }
    try node.register("web", port: silent.port)
    let browser = try await Browser(nodePort: node.port)
    defer { browser.close() }
    let answer = try await browser.get(host: "web.localhost")
    #expect(answer.status == 502)
    #expect(try node.isLive("web"))
}

@Test func `a GET the dev server drops on a reused connection is sent again once; a POST is not`() async throws {
    let node = try TestNode()
    // Each connection's second request is dropped, as by a dev server that closed it while it sat idle.
    let vite = try DevServer { nth, _ in nth == 2 ? .close : .answer }
    defer { node.stop(); vite.stop() }
    try node.register("web", port: vite.port)
    let browser = try await Browser(nodePort: node.port)
    defer { browser.close() }
    #expect(try await browser.get(host: "web.localhost").status == 200)
    #expect(try await browser.get(host: "web.localhost").status == 200)
    #expect(try await browser.request(.POST, host: "web.localhost").status == 502)
    #expect(vite.counts.withLockedValue(\.methods) == ["GET", "GET", "GET", "POST"])
    #expect(try node.isLive("web"))
}

@Test func `an idle connection to the dev server closes at the idle limit`() async throws {
    let node = try TestNode(idleMilliseconds: 300)
    let vite = try DevServer()
    defer { node.stop(); vite.stop() }
    try node.register("web", port: vite.port)
    let browser = try await Browser(nodePort: node.port)
    defer { browser.close() }
    #expect(try await browser.get(host: "web.localhost").status == 200)
    #expect(await eventually(within: 180) { vite.counts.withLockedValue(\.open) == 0 })
    #expect(vite.counts.withLockedValue(\.opened) == 1)
}

@Test func `a dev server that starts on a new port gets new connections, and the old idle ones close`() async throws {
    let node = try TestNode()
    let before = try DevServer()
    let after = try DevServer()
    defer { node.stop(); before.stop(); after.stop() }
    try node.register("web", port: before.port)
    let browser = try await Browser(nodePort: node.port)
    defer { browser.close() }
    #expect(try await browser.get(host: "web.localhost").status == 200)
    try node.register("web", port: after.port)
    #expect(await eventually(within: 180) { before.counts.withLockedValue(\.open) == 0 })
    #expect(try await browser.get(host: "web.localhost").status == 200)
    #expect(after.counts.withLockedValue(\.methods) == ["GET"])
}

@Test func `a request whose browser leaves while it waits for a connection takes none`() async throws {
    let node = try TestNode()
    let vite = try DevServer { _, _ in .hold }
    defer { node.stop(); vite.stop() }
    try node.register("web", port: vite.port)
    let nodePort = node.port
    let busy = Task { try await burst(
        maxDevServerConnections,
        to: nodePort,
        host: "web.localhost",
        connections: maxDevServerConnections,
    ) }
    #expect(await eventually(within: 180) { vite.heldCount == maxDevServerConnections })
    let leaving = try await Browser(nodePort: node.port)
    let left = Task { try? await leaving.get(host: "web.localhost") }
    #expect(try await eventually(within: 180) { try node.waiting(port: vite.port) == 1 })
    leaving.close()
    _ = await left.value
    #expect(try await eventually(within: 180) { try node.waiting(port: vite.port) == 0 })
    vite.release()
    #expect(try await busy.value.allSatisfy { $0 == 200 })
    // A connection the left request took would close at once; the pool keeps all 32 idle.
    try await Task.sleep(for: .milliseconds(300))
    #expect(vite.counts.withLockedValue(\.closed) == 0)
}

@Test func `a request that waits when the dev server starts on a new port gets a 502, and the project stays live`(
) async throws {
    let node = try TestNode()
    let before = try DevServer { _, _ in .hold }
    let after = try DevServer()
    defer { node.stop(); before.stop(); after.stop() }
    try node.register("web", port: before.port)
    let nodePort = node.port
    let busy = Task {
        try await burst(
            maxDevServerConnections,
            to: nodePort,
            host: "web.localhost",
            connections: maxDevServerConnections,
        )
    }
    #expect(await eventually(within: 180) { before.heldCount == maxDevServerConnections })
    let waiting = try await Browser(nodePort: node.port)
    defer { waiting.close() }
    let waited = Task { try await waiting.get(host: "web.localhost").status }
    #expect(try await eventually(within: 180) { try node.waiting(port: before.port) == 1 })
    try node.register("web", port: after.port)
    #expect(try await waited.value == 502)
    before.release()
    #expect(try await busy.value.allSatisfy { $0 == 200 })
    #expect(try node.isLive("web"))
    #expect(try await waiting.get(host: "web.localhost").status == 200)
    #expect(after.counts.withLockedValue(\.methods) == ["GET"])
}
