// The node's port on 127.0.0.1, which it takes before it builds a part and listens on once every part is ready.
@testable import DevsiteNode
import NIOConcurrencyHelpers
import Testing

private let noHome = ["DEVSITE_USER_HOME": "/nonexistent"]

@Test func `a browser that connects before the node listens gets its answer once it does`() async throws {
    let node = try Node(port: 0, peerPort: nil, env: noHome, sources: .thisMac(noHome), makeUpdater: nil)
    let connected = NIOLockedValueBox(false)
    let connecting = Task {
        let browser = try await Browser(nodePort: node.port)
        connected.withLockedValue { $0 = true }
        return browser
    }
    try await Task.sleep(for: .milliseconds(300))
    #expect(!connected.withLockedValue { $0 })
    let channel = try node.listen()
    defer { channel.close(promise: nil) }
    let browser = try await connecting.value
    defer { browser.close() }
    #expect(try await browser.get(host: "127.0.0.1:\(node.port)").status == 404)
}

@Test func `a port another node holds is refused before the second node reads or writes a file`() throws {
    let first = try TestNode()
    defer { first.stop() }
    #expect {
        try Node(port: first.port, peerPort: nil, env: noHome, sources: .thisMac(noHome), makeUpdater: nil)
    } throws: { error in
        if case NodeError.portTaken(first.port) = error {
            return true
        }
        return false
    }
}
