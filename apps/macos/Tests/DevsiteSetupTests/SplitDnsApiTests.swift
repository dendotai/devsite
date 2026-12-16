// The split DNS route through Tailscale's API (#110), against a local server in place of it.
import DevsiteMachine
import os
import Testing

private let secret = "tskey-client-k123CNTRL-abc456"

/// Tailscale's token and split DNS endpoints: a token for the secret alone, and the routes a PATCH changes.
private func tailscaleApi(_ routes: OSAllocatedUnfairLock<[String: [String]]>) throws -> HttpStandIn {
    try HttpStandIn(answersWhile: nil, log: nil, answerRequest: { request in
        switch (request.method, request.path) {
        case ("POST", "/api/v2/oauth/token"):
            let form = Set(request.body.split(separator: "&").map(String.init))
            let sent: Set = ["grant_type=client_credentials", "client_id=k123CNTRL", "client_secret=\(secret)"]
            return form == sent ? (200, #"{"access_token":"tskey-api-t","expires_in":3600}"#) : (401, "{}")
        case (_, "/api/v2/tailnet/-/dns/split-dns"):
            guard request.authorization == "Bearer tskey-api-t" else { return (401, "{}") }
            if request.method == "PATCH" {
                guard request.body == #"{"internal":["100.64.0.2"]}"# else { return (400, "{}") }
                routes.withLock { $0["internal"] = ["100.64.0.2"] }
            }
            return (200, json(routes.withLock { $0 }))
        default:
            return (404, "{}")
        }
    })
}

@Test func `the node's secret reads the internal route and writes a new one`() async throws {
    let routes = OSAllocatedUnfairLock(initialState: ["internal": ["100.64.0.1"], "corp": ["10.0.0.1"]])
    let server = try tailscaleApi(routes)
    defer { server.stop() }
    let api = SplitDnsApi(secret: secret, env: ["DEVSITE_TAILSCALE_API": server.url])
    #expect(await api.read() == ["100.64.0.1"])
    #expect(await api.write("100.64.0.2"))
    #expect(await api.read() == ["100.64.0.2"])
}

@Test func `a tailnet with no internal route reads as no IP`() async throws {
    let server = try tailscaleApi(OSAllocatedUnfairLock(initialState: ["corp": ["10.0.0.1"]]))
    defer { server.stop() }
    #expect(await SplitDnsApi(secret: secret, env: ["DEVSITE_TAILSCALE_API": server.url]).read() == [])
}

@Test func `a secret Tailscale refuses gives no answer and writes nothing`() async throws {
    let routes = OSAllocatedUnfairLock(initialState: ["internal": ["100.64.0.1"]])
    let server = try tailscaleApi(routes)
    defer { server.stop() }
    let api = SplitDnsApi(secret: "tskey-client-k999CNTRL-wrong", env: ["DEVSITE_TAILSCALE_API": server.url])
    #expect(await api.read() == nil)
    #expect(await !api.write("100.64.0.2"))
    #expect(routes.withLock { $0 } == ["internal": ["100.64.0.1"]])
}
