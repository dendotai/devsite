// What a client gets of a project, against the record the node stores of it.
@testable import DevsiteNode
import Foundation
import Testing

private func json(_ request: URLRequest) async throws -> [String: Any] {
    let (data, _) = try await URLSession.shared.data(for: request)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test func `a client gets a project's fields, and the dev server's process stays in the node's records`() async throws {
    let node = try TestNode()
    defer { node.stop() }
    let devServer = try DevServer()
    let api = try #require(URL(string: "http://127.0.0.1:\(node.port)"))
    var start = URLRequest(url: api.appending(path: "projects/web"))
    start.httpMethod = "PUT"
    start.httpBody = Data(#"{"port":\#(devServer.port),"folder":"/Users/me/web","pid":\#(getpid())}"#.utf8)

    let started = try await json(start)
    let status = try await json(URLRequest(url: api.appending(path: "status")))

    let listed = try #require((status["projects"] as? [String: [String: Any]])?["web"])
    for answer in [started, listed] {
        // startCommand is there only when the node finds the command that started the tests.
        #expect(Set(answer.keys).subtracting(["startCommand"]) == [
            "project", "port", "folder", "machine", "live", "lastUsed", "devsiteVersion",
        ])
    }
    #expect(node.core.project("web")?.process?.pid == Int(getpid()))
}
