// The node's API against node-api-samples.json of the npm package, which its TypeScript tests read too (packages/devsite/tests/node-api.test.ts), so a value changed in one language fails the other's tests.
import DevsiteNodeApi
import Foundation
import Testing

private struct Samples: Decodable {
    struct Names: Decodable {
        let valid: [String]
        let invalid: [String]
    }

    struct Versions: Decodable {
        let first: String
        let second: String
        let firstIsOlder: Bool
    }

    let nodePort: Int
    let names: Names
    let versions: [Versions]
    let status: Status
    let routes: [RouteState]
    let peers: [PeerState]
}

private func readSamplesFile() throws -> Data {
    let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    return try Data(contentsOf: repo.appending(path: "packages/devsite/tests/node-api-samples.json"))
}

private func readSamples() throws -> Samples {
    try JSONDecoder().decode(Samples.self, from: readSamplesFile())
}

/// The value as JSON holds the fields of the sample: no more, no fewer, and null where the sample has null.
private func expectSample(_ value: some Encodable, _ key: String) throws {
    let file = try #require(JSONSerialization.jsonObject(with: readSamplesFile()) as? [String: Any])
    let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    #expect(try sent as? NSObject == #require(file[key] as? NSObject))
}

@Test func `the port`() throws {
    #expect(try readSamples().nodePort == nodePort)
}

@Test func `the name rule`() throws {
    let names = try readSamples().names
    #expect(names.valid.filter { !isName($0) }.isEmpty)
    #expect(names.invalid.filter { isName($0) }.isEmpty)
}

@Test func `the version comparison`() throws {
    for pair in try readSamples().versions {
        #expect(isOlder(pair.first, pair.second) == pair.firstIsOlder, "\(pair.first) and \(pair.second)")
    }
}

@Test func `GET status`() throws {
    let status = Status(
        version: "2.1.0", pid: 4242,
        projects: [
            "web": Project(
                project: "@acme/web", port: 52011, folder: "/Users/me/Projects/web", machine: "MacBook Pro",
                live: true, lastUsed: "2026-01-31T09:00:00Z", devsiteVersion: "2.1.0",
                startCommand: StartCommand(cwd: "/Users/me/Projects/web", command: "bun dev"),
            ),
            "shop": Project(
                project: "shop", port: 52012, folder: "/Users/me/Projects/shop", machine: "MacBook Pro",
                live: false, lastUsed: "2026-01-30", devsiteVersion: "2.0.0", startCommand: nil,
            ),
        ],
        runtime: "/Applications/devsite.app/Contents/MacOS/devsite", answersOnTailnet: true,
        tailnetListeners: [
            TailnetListener(address: "100.64.0.1:47380", error: nil, fallback: nil),
            TailnetListener(address: "[fd7a::1]:47380", error: "EADDRINUSE", fallback: "[fd7a::1]:47381"),
        ],
        route: .main(ip: "100.64.0.1"), tailnetName: "MacBook Pro",
    )
    try expectSample(status, "status")
    #expect(try readSamples().status == status)
}

@Test func `the route states`() throws {
    let routes: [RouteState] = [
        .main(ip: "100.64.0.1"), .follower(machine: "Mac mini", ip: "100.64.0.2"), .noSecret,
        .unknown(why: "the route is not read yet"),
    ]
    try expectSample(routes, "routes")
    #expect(try readSamples().routes == routes)
}

@Test func `GET peers`() throws {
    let states: [(Int, PeerState.State)] = [
        (47380, .sameProtocol), (47380, .denied), (47380, .refused), (47380, .timeout), (47380, .blocked),
        (47380, .notANode(programOnUpMachine: false)), (47381, .notANode(programOnUpMachine: true)),
        (47380, .otherProtocol(2)), (47380, .otherProtocol(nil)),
    ]
    let peers = states.map { PeerState(machine: "Mac mini", ip: "100.64.0.2", port: $0, state: $1) }
    try expectSample(peers, "peers")
    #expect(try readSamples().peers == peers)
}
