// The node frees what it holds for a request once the request ends, however it ends. Each test runs in a process of its own, where macOS's `heap` counts the objects of that test's nodes alone.
import DevsiteMachine
import DevsiteNodeApi
@testable import DevsitePeers
import Foundation
import Testing

/// The node's classes that live as long as one request or one browser connection.
private let requestClasses = ["AnswerHandler", "Exchange", "RequestHandler"]

/// How many objects of each request class this process holds; a class with none is left out.
private func requestObjects() async throws -> [String: Int] {
    let environment = ProcessInfo.processInfo.environment
    let heap = await ProgramCall("/usr/bin/heap", [String(getpid())], env: environment, seconds: 120).run()
    let rows = try #require(heap.succeeded, "heap cannot read this process")
    var counts: [String: Int] = [:]
    // A row is: count, bytes, average, class name, type, binary.
    for row in rows.split(separator: "\n") {
        guard let found = row.prefixMatch(of: /\s*(\d+)\s+\d+\s+[\d.]+\s+(\w+)\s+Swift\s/) else { continue }
        if requestClasses.contains(String(found.2)) {
            counts[String(found.2)] = Int(found.1)
        }
    }
    return counts
}

/// The node closes a connection a moment after its answer, so a count that differs is read again.
private func expectRequestObjects(_ expected: [String: Int]) async throws {
    var held: [String: Int] = [:]
    _ = try await eventually(within: 60) {
        held = try await requestObjects()
        return held == expected
    }
    #expect(held == expected)
}

/// With one request open, each node it passes holds one object of each class, so a renamed class fails here and never passes as freed memory.
private func expectOneRequestInMemory(nodes: Int) async throws {
    try await expectRequestObjects(Dictionary(uniqueKeysWithValues: requestClasses.map { ($0, nodes) }))
}

private func expectNoRequestInMemory() async throws {
    try await expectRequestObjects([:])
}

@Test func `a request to a dev server is freed after its answer, after its browser left, and after a failure`(
) async {
    await #expect(processExitsWith: .success) {
        let node = try TestNode()
        let vite = try DevServer.failing()
        defer { node.stop(); vite.stop() }
        try await node.start("web", on: vite)
        let left = try await RawConnection.get("/wait", host: "web.internal", nodePort: node.port)
        #expect(await eventually(within: 60) { vite.heldCount == 1 })
        try await expectOneRequestInMemory(nodes: 1)
        left.close()
        try await expectNoRequestInMemory()
        for _ in 0 ..< 3 {
            #expect(try await node.visit("web.internal").body == "ok")
        }
        try await expectNoRequestInMemory()
        #expect(try await node.visit("web.internal", "/drop").status == 502)
        let cut = try await RawConnection.get("/cut", host: "web.internal", nodePort: node.port)
        #expect(await cut.readToEnd().hasSuffix("partial"))
        try await expectNoRequestInMemory()
    }
}

@Test func `a relayed request is freed after its answer, and after its browser left`() async {
    await #expect(processExitsWith: .success) {
        let vite = try DevServer.failing()
        defer { vite.stop() }
        try await relayMachines { _, here, there, _ in
            try await there.start("web", on: vite)
            let left = try await RawConnection.get("/wait", host: "web.internal", nodePort: here.port)
            #expect(await eventually(within: 60) { vite.heldCount == 1 })
            try await expectOneRequestInMemory(nodes: 2)
            left.close()
            try await expectNoRequestInMemory()
            for _ in 0 ..< 3 {
                #expect(try await here.visit("web.internal").body == "ok")
            }
            try await expectNoRequestInMemory()
        }
    }
}

@Test func `a relayed request is freed after the other machine's Caddy closes, after a cut answer, and after a sleep`(
) async {
    await #expect(processExitsWith: .success) {
        let vite = try DevServer.failing()
        defer { vite.stop() }
        try await relayMachines(signedBy: TestCa.shared.get(), follows: true) { machines, here, there, caddy in
            try await there.start("web", on: vite)
            async let closed = here.visit("web.internal", "/wait")
            #expect(await eventually(within: 60) { vite.heldCount == 1 })
            caddy.closeConnections()
            #expect(try await closed.status == 502)
            // A request sent before this node reads the close fails with the old connection, so one answer comes first.
            #expect(try await eventually(within: 30) { try await here.visit("web.internal").status == 200 })
            let cut = try await RawConnection.get("/cut", host: "web.internal", nodePort: here.port)
            #expect(await cut.readToEnd().contains("partial"))
            try await expectNoRequestInMemory()
            async let slept = here.visit("web.internal", "/wait")
            #expect(await eventually(within: 60) { vite.heldCount == 2 })
            try await machines.sleep(there)
            #expect(try await slept.body.contains("which went to sleep"))
            try await expectNoRequestInMemory()
        }
    }
}
