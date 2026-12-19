// Caddy's one route for every devsite name, the LAN guard, and the "node not running" page, as the real `caddy adapt` makes the setup's files into JSON, which is what a reload loads.
@testable import DevsiteCaddy
import DevsiteMachine
import Foundation
import Testing

/// The JSON of devsite.d behind the Caddyfile the setup writes on a machine with no Caddyfile.
private func adapted(page: String = downPage) throws -> [String: Any] {
    let dir = try ScratchDir()
    try writeDevsiteFiles(into: "\(dir.path)/devsite.d", page: page)
    try planCaddyfile("", pinRoot: "\(dir.path)/storage", dropBinds: false).next
        .write(toFile: "\(dir.path)/Caddyfile", atomically: true, encoding: .utf8)
    let adapt = try ProgramCall(
        caddyProgram(), ["adapt", "--config", "\(dir.path)/Caddyfile"],
        env: ProcessInfo.processInfo.environment, seconds: 30,
    ).runNow()
    try #require(adapt.status == 0, "caddy adapt failed")
    return try #require(JSONSerialization.jsonObject(with: Data(adapt.raw.utf8)) as? [String: Any])
}

/// The value as JSON with sorted keys, so two values compare as text.
private func json(_ value: Any?) -> String {
    guard let value, let data = try? JSONSerialization.data(
        withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes],
    ) else { return "null" }
    return String(bytes: data, encoding: .utf8) ?? ""
}

/// The JSON text with sorted keys.
private func json(parsing text: String) -> String {
    json(try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed))
}

private extension [String: Any] {
    func at(_ path: Any...) -> Any? {
        path.reduce(self as Any?) { value, step in
            if let key = step as? String {
                return (value as? [String: Any])?[key]
            }
            guard let list = value as? [Any], let index = step as? Int else { return nil }
            return index >= 0 ? list.indices.contains(index) ? list[index] : nil : list.last
        }
    }

    /// The server of devsite's route: Caddy names it.
    var server: [String: Any] {
        ((at("apps", "http", "servers") as? [String: Any])?.values.first as? [String: Any]) ?? [:]
    }

    /// The routes inside devsite's route, in the order Caddy runs them: the encoding of a relayed answer, the LAN guard, the pass to the main machine, and the node.
    var devsiteRoutes: [[String: Any]] {
        server.at("routes", 0, "handle", 0, "routes") as? [[String: Any]] ?? []
    }

    var proxyToNode: [String: Any] {
        devsiteRoutes.last?.at("handle", 0) as? [String: Any] ?? [:]
    }

    /// The handlers of the last error route: the node did not answer, and the request went to no main machine.
    var downHandlers: [Any] {
        server.at(
            "errors",
            "routes",
            0,
            "handle",
            0,
            "routes",
            0,
            "handle",
            0,
            "routes",
            -1,
            "handle",
            0,
            "routes",
            0,
            "handle",
        )
            as? [Any] ?? []
    }
}

/// Run apart from the other node tests (scripts/test): each starts Caddy processes, which on GitHub's runner left the nodes too little time.
struct RealCaddyRoute {
    @Test func `one route takes every .internal and .localhost name, and guards it before it proxies to the node`(
    ) throws {
        let config = try adapted()
        #expect(json(config.server.at("routes", 0, "match")) ==
            json(parsing: #"[{"host":["*.internal","*.localhost"]}]"#))
        let routes = config.devsiteRoutes
        try #require(routes.count == 4)
        #expect(json(routes[1]) == json(parsing: #"""
        {"match":[{"not":[{"remote_ip":{"ranges":["127.0.0.1","::1","100.64.0.0/10"]}}]}],
         "handle":[{"handler":"static_response","abort":true}]}
        """#))
        #expect(json(routes[2]["match"]) == json(parsing: #"[{"header":{"Devsite-Pass":["to-main"]}}]"#))
        #expect(config.proxyToNode["handler"] as? String == "reverse_proxy")
        #expect(json(config.proxyToNode["upstreams"]) == json(parsing: #"[{"dial":"127.0.0.1:47380"}]"#))
    }

    @Test func `only an answer another machine's node relays is compressed, as it crosses the tailnet`() throws {
        let encoding = try adapted().devsiteRoutes.filter { route in
            (route["handle"] as? [[String: Any]])?.contains { $0["handler"] as? String == "encode" } == true
        }
        try #require(encoding.count == 1)
        #expect(json(encoding[0]["match"]) == json(parsing: #"[{"header":{"Devsite-Relayed":["*"]}}]"#))
        #expect(json(encoding[0].at("handle", 0, "encodings")) == json(parsing: #"{"zstd":{},"gzip":{}}"#))
    }

    @Test func `at most 100 connections go from Caddy to the node, under its listen queue`() throws {
        #expect(try json(adapted().proxyToNode["transport"]) ==
            json(parsing: #"{"protocol":"http","max_conns_per_host":100}"#))
    }

    @Test func `every answer but a WebSocket's 101 tells the browser not to use HTTP/3`() throws {
        #expect(try json(adapted().proxyToNode["handle_response"]) == json(parsing: #"""
        [{"match":{"status_code":[2,3,4,5]},
          "routes":[{"handle":[{"handler":"headers","response":{"deferred":true,"set":{"Alt-Svc":["clear"]}}},
                               {"handler":"copy_response"}]}]}]
        """#))
    }

    @Test func `each name's certificate is signed at its first handshake, from Caddy's own CA, after the node is asked`(
    ) throws {
        let config = try adapted()
        #expect(json(config.at("apps", "tls", "automation", "policies")) == json(parsing: #"""
        [{"subjects":["*.internal","*.localhost"],"issuers":[{"module":"internal","lifetime":432000000000000}],
          "on_demand":true}]
        """#))
        #expect(json(config.at("apps", "tls", "automation", "on_demand")) == json(parsing: #"""
        {"permission":{"endpoint":"http://127.0.0.1:47380/tls-allowed","module":"http"}}
        """#))
    }

    @Test func `a node that does not answer: Caddy answers the 'node not running' page as HTML, with 502`() throws {
        let handlers = try adapted().downHandlers
        try #require(handlers.count == 2)
        #expect(json(handlers[0]) == json(parsing: #"""
        {"handler":"headers","response":{"set":{"Alt-Svc":["clear"],"Cache-Control":["no-store"],
         "Connection":["close"],"Content-Type":["text/html; charset=utf-8"]}}}
        """#))
        #expect(json(handlers[1]) == json(["handler": "static_response", "status_code": 502, "body": downPage]))
    }

    @Test func `the shipped 'node not running' page passes the render checks`() throws {
        let body = try adapted(page: nodeDownPage).downHandlers.last as? [String: Any]
        #expect((body?["body"] as? String)?.contains("the devsite node is not running") == true)
    }

    @Test func `doctor finds the LAN guard in the route the setup writes, after the encoding of a relayed answer`(
    ) throws {
        let route = try #require(adapted().server.at("routes", 0) as? [String: Any])
        #expect(sourcesGuardLetsIn(route) == [])
    }
}
