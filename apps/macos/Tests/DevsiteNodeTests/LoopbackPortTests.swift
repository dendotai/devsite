// The node's port on 127.0.0.1, which it takes before it builds a part and listens on once every part is ready.
@testable import DevsiteNode
import DevsiteNodeApi
import Testing

@Test func `a node that has its port and does not listen yet refuses a connection`() async throws {
    let node = try Node(port: 0, peerPort: nil, env: ["DEVSITE_USER_HOME": "/nonexistent"], makeUpdater: nil)
    #expect(isPort(node.port))
    await #expect(throws: (any Error).self) { try await Browser(nodePort: node.port) }
    let channel = try node.listen()
    defer { channel.close(promise: nil) }
    let browser = try await Browser(nodePort: node.port)
    defer { browser.close() }
    #expect(try await browser.get(host: "127.0.0.1:\(node.port)").status == 404)
}

@Test func `a port another node holds is refused before the second node reads or writes a file`() throws {
    let first = try TestNode()
    defer { first.stop() }
    #expect {
        try Node(port: first.port, peerPort: nil, env: ["DEVSITE_USER_HOME": "/nonexistent"], makeUpdater: nil)
    } throws: { error in
        if case NodeError.portTaken(first.port) = error {
            return true
        }
        return false
    }
}
