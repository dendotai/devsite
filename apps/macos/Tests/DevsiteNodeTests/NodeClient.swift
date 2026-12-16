// What a client asks a node over HTTP on 127.0.0.1: the Vite plugin, `init`, and `doctor` through its API, and a browser through Caddy.
import DevsiteNodeApi
import Foundation
import NIOHTTP1
import Testing

/// What the Vite plugin sends at the start of a dev server.
struct StartBody: Encodable {
    var port: Int
    var folder = "/Users/me/Projects/web"
    var project: String?
    var devsiteVersion: String?
    var pid: Int?
}

protocol NodeClient {
    /// The node's port on 127.0.0.1.
    var port: Int { get }
}

extension TestNode: NodeClient {}

extension TestMachine: NodeClient {
    var port: Int {
        node.port
    }
}

extension NodeClient {
    /// One request on a connection of its own, as Caddy sends it: the visited host in the Host header.
    func visit(_ request: BrowserRequest) async throws -> Answer {
        let browser = try await Browser(nodePort: port)
        defer { browser.close() }
        return try await browser.send(request)
    }

    func visit(_ host: String) async throws -> Answer {
        try await visit(host, "/")
    }

    func visit(_ host: String, _ path: String) async throws -> Answer {
        try await visit(BrowserRequest(host: host, path: path))
    }

    func ask(_ method: HTTPMethod, _ path: String) async throws -> Answer {
        try await ask(method, path, body: "")
    }

    func ask(_ method: HTTPMethod, _ path: String, body: String) async throws -> Answer {
        try await visit(BrowserRequest(method: method, host: "127.0.0.1:\(port)", path: path, body: body))
    }

    @discardableResult
    func start(_ name: String, _ start: StartBody) async throws -> Answer {
        let body = try String(bytes: JSONEncoder().encode(start), encoding: .utf8)
        return try await ask(.PUT, "/projects/\(name)", body: #require(body))
    }

    @discardableResult
    func start(_ name: String, on devServer: DevServer) async throws -> Answer {
        try await start(name, StartBody(port: devServer.port))
    }

    func stop(_ name: String, port: Int) async throws {
        #expect(try await ask(.POST, "/projects/\(name)/stop", body: #"{"port":\#(port)}"#).status == 200)
    }

    func status() async throws -> Status {
        try await ask(.GET, "/status").read(Status.self)
    }

    /// Whether the node finds that nothing listens on the project's port. On a busy machine its check of 300 ms can end before the refusal is read, and the next one asks again.
    func findsStopped(_ name: String) async throws -> Bool {
        try await eventually(within: 30) { try await status().projects[name]?.live == false }
    }

    func peers() async throws -> [PeerState] {
        try await ask(.GET, "/peers").read([PeerState].self)
    }
}

/// The `error` of the API's answer.
func errorText(_ answer: Answer) throws -> String? {
    try answer.read([String: String].self)["error"]
}
