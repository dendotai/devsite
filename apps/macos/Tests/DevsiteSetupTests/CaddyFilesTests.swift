// The Caddyfile edit, devsite's files, and the JSON edit, as functions: each Caddyfile case also checks that a second edit changes nothing, as a second run of the setup.
@testable import DevsiteCaddy
@testable import DevsiteSetup
import DevsiteSteps
import Foundation
import Testing

private func devsiteGlobalBlock(_ root: String) -> String {
    """
    {
    \t# Pin PKI storage so Caddy's local CA is the SAME no matter how Caddy runs
    \t# it (the always-on service vs a foreground process). Every device trusts
    \t# this one CA root: \(root)/pki/authorities/local/root.crt
    \tstorage file_system {
    \t\troot "\(root)"
    \t}
    \t# devsite: Caddy asks the devsite node before it signs a certificate for a name.
    \ton_demand_tls {
    \t\task http://127.0.0.1:47380/tls-allowed
    \t}
    }
    """
}

/// The edit as a user Caddy gets it, checked to change nothing the second time.
private func edit(_ text: String, pin: String? = "/data") -> String {
    let next = planCaddyfile(text, pinRoot: pin, dropBinds: true).next
    #expect(planCaddyfile(next, pinRoot: pin, dropBinds: true).next == next)
    return next
}

@Test func `an empty Caddyfile gets the global block and the import line`() {
    #expect(edit("") == "\(devsiteGlobalBlock("/data"))\n\n\(importLine)\n")
}

@Test func `content outside devsite's lines stays byte for byte`() {
    let mine = "# Welcome to Caddy!\n\n:80 {\n\trespond \"hi\"\n}\n\n:8081 {\n    respond \"spaces, not tabs\"\n}\n"
    let next = edit(mine)
    #expect(next.contains(mine))
    #expect(next.contains(importLine))
}

@Test func `a global block of the user's own stays in place and gets devsite's lines once`() throws {
    let next = edit("# my note\n{\n\temail den@example.com\n}\n\n:8080 {\n\trespond \"ok\"\n}\n")
    #expect(next.hasPrefix("# my note\n{\n\temail den@example.com\n"))
    #expect(next.contains("storage file_system"))
    #expect(!next.contains("local_certs"))
    let firstClose = try #require(next.range(of: "}")?.lowerBound)
    #expect(next.range(of: importLine).map { $0.lowerBound > firstClose } == true)
}

@Test func `a default_bind line leaves the user's global block; the rest of the block stays`() {
    let result = planCaddyfile(
        "{\n\temail den@example.com\n\tdefault_bind 127.0.0.1 100.64.0.9\n}\n",
        pinRoot: "/data",
        dropBinds: true,
    )
    #expect(result.removedBinds == ["default_bind 127.0.0.1 100.64.0.9"])
    #expect(!result.next.contains("default_bind"))
    #expect(result.next.contains("\temail den@example.com"))
}

@Test func `a global block left with only devsite's lines once default_bind goes is rendered again`() {
    let text = "{\n\tstorage file_system {\n\t\troot \"/somewhere\"\n\t}\n"
        + "\t# keep off the Wi-Fi\n\tdefault_bind 127.0.0.1\n}\n"
    #expect(edit(text, pin: nil) == "\(devsiteGlobalBlock("/somewhere"))\n\n\(importLine)\n")
}

@Test func `a root Caddy keeps default_bind`() {
    let text = "{\n\tdefault_bind 127.0.0.1\n}\n"
    #expect(planCaddyfile(text, pinRoot: nil, dropBinds: false).next.contains("default_bind 127.0.0.1"))
}

@Test func `the user's sites with no guard: a site block, a braceless site, and an import`() {
    let sites = unguardedSites(
        "{\n}\n\nimport sites/*\n\na.localhost {\n\trespond \"#{\"\n}\n\n" +
            "b.localhost {\n\timport devsite-guard\n}\n",
    )
    #expect(sites.map(\.address) == ["import sites/*", "a.localhost"])
    #expect(sites.map(\.line) == [nil, 5])
    #expect(unguardedSites(":80\nrespond \"x\"\n").map(\.line) == [nil])
    #expect(bindsGuardAllows(["default_bind 127.0.0.1 100.64.0.9 tcp4/::1"]))
    #expect(!bindsGuardAllows(["default_bind 192.168.1.5"]))
}

@Test func `guard.caddy is devsite's snippet, with devsite's matcher name`() {
    #expect(renderGuardFile() == """
    # devsite: `import devsite-guard` in a site block keeps the LAN out of it
    (devsite-guard) {
    \t@devsite_outside not remote_ip 127.0.0.1 ::1 100.64.0.0/10
    \tabort @devsite_outside
    }

    """)
}

@Test func `node.caddy opens with the on-demand TLS of Caddy's own CA, then the guard`() throws {
    let route = try renderNodeRoute(page: nodeDownPage)
    #expect(route.contains(
        "*.internal, *.localhost {\n\ttls {\n\t\tissuer internal {\n" +
            "\t\t\tlifetime 120h\n\t\t}\n\t\ton_demand\n\t}\n",
    ))
    #expect(route.contains("\t@outside not remote_ip 127.0.0.1 ::1 100.64.0.0/10\n\tabort @outside\n"))
    #expect(route.contains("the devsite node is not running"))
    #expect(!route.contains("<!--"))
}

@Test func `a page with a brace Caddy would read as a placeholder is refused`() {
    #expect(throws: StopError.self) { try renderNodeRoute(page: "<p>{env.HOME}</p>") }
    do {
        _ = try renderNodeRoute(page: "<p>{env.HOME}</p>")
    } catch {
        #expect(error.message == "assets/node-down.html line 1 holds `{e`, which Caddy reads as a placeholder")
    }
    do {
        _ = try renderNodeRoute(page: "<p>\n  HTML\n</p>")
    } catch {
        #expect(error.message == "assets/node-down.html line 2 is `HTML`, which ends the page early")
    }
}

@Test func `the route printed as JSON answers one line of text, not the page`() throws {
    let route = try renderNodeRoute(page: nil)
    #expect(route.contains("\t\trespond \"devsite: the devsite node does not answer — run bunx devsite doctor\" 502"))
    #expect(route.contains("\t\t\tConnection close"))
    #expect(!route.contains("<html"))
}

// MARK: - The JSON edit

private let objects = DevsiteObjects(
    route: .object([("handle", .array([]))]),
    errors: .object([("handle", .array([]))]),
    policy: .object([("on_demand", .bool(true))]),
    ask: .object([("permission", .object([]))]),
)

@Test func `the ops put devsite's objects first and tagged, and a second plan finds nothing to do`() throws {
    let config = try #require(Json
        .parse(#"{"apps":{"http":{"servers":{"mine":{"listen":[":443"],"routes":[{"handle":[]}]}}}}}"#))
    let ops = planOps(config, objects)
    #expect(ops.map { "\($0.method) \($0.path)" } == [
        "PUT /config/apps/http/servers/mine/routes/0",
        "PUT /config/apps/http/servers/mine/errors",
        "PUT /config/apps/tls",
        "PUT /config/apps/tls/automation/on_demand",
    ])
    let next = ops.reduce(config, applyOp)
    #expect(next.value(at: ["apps", "http", "servers", "mine", "routes", "0", "@id"])?.text == "devsite.node.mine")
    #expect(planOps(next, objects).isEmpty)
    let changed = DevsiteObjects(
        route: .object([("handle", .array([.null]))]),
        errors: objects.errors,
        policy: objects.policy,
        ask: objects.ask,
    )
    #expect(planOps(next, changed).map(\.path) == ["/id/devsite.node.mine"])
}

@Test func `a Caddy with no config, or one that answers null, gets a server devsite that listens on 443`() {
    for config: Json? in [nil, .null] {
        let ops = planOps(config, objects)
        #expect(ops.map(\.path) == ["/config/apps", "/config/apps/tls", "/config/apps/tls/automation/on_demand"])
        #expect(ops.first?.planLine == "adds a server devsite that listens on :443, with devsite's route")
    }
}

@Test func `an ask of the user's own stays`() throws {
    let config = try #require(Json.parse(#"{"apps":{"tls":{"automation":{"on_demand":{"mine":true}}}}}"#))
    #expect(!planOps(config, objects).contains { $0.path.hasSuffix("on_demand") })
}

@Test func `an edited JSON file keeps its key order and its indent`() throws {
    let text = "{\n\t\"z\": 1,\n\t\"a\": {\"b\": [1, 2.5, \"x\\n\"]}\n}\n"
    let config = try #require(Json.parse(text))
    #expect(formatLike(text, config) ==
        "{\n\t\"z\": 1,\n\t\"a\": {\n\t\t\"b\": [\n\t\t\t1,\n\t\t\t2.5,\n\t\t\t\"x\\n\"\n\t\t]\n\t}\n}\n")
    #expect(formatLike("{\"a\":[]}", config) == "{\"z\":1,\"a\":{\"b\":[1,2.5,\"x\\n\"]}}")
    #expect(formatLike("{\n  \"a\": 1\n}", .object([("a", .object([]))])) == "{\n  \"a\": {}\n}")
}
