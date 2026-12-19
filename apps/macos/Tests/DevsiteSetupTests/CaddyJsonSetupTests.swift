// `devsite setup` for a Caddy with no Caddyfile: a JSON config it edits, a config file it prints the JSON for, and a Caddy with no config file it writes through the admin API. The built program run over a scratch machine (Tests/DevsiteSetupTests/Machine.swift).
@testable import DevsiteCaddy
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

// MARK: - A Caddy with no Caddyfile

private var userJson: [String: Any] {
    let mine: [String: Any] = ["listen": [":443"], "routes": [["match": [["host": ["a.example"]]], "handle": []]]]
    return ["apps": ["http": ["servers": ["mine": mine]]]]
}

/// A JSON config of the user's at caddy.json, written with 2-space indents, and Homebrew's Caddy running with it.
private func jsonMachine() throws -> (Machine, String) {
    let machine = Machine(caddyfile: "")
    let path = "\(machine.prefix)/etc/caddy.json"
    let text = try String(
        bytes: JSONSerialization.data(withJSONObject: userJson, options: [.prettyPrinted, .sortedKeys]),
        encoding: .utf8,
    ) ?? ""
    write(text + "\n", to: path)
    try machine.adminAnswers(routes: [])
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(path)")
    try machine.nodeAnswers()
    machine.caddyAnswers(routes: [])
    return (machine, path)
}

@Test func `a JSON config: devsite's objects go into the file, with its diff, one copy, and a reload`(
) throws {
    let (machine, path) = try jsonMachine()
    let original = readText(path)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("+++ caddy.json"))
    #expect(result.stdout.contains(/\n\+ +"@id": "devsite.node.mine",\n/))
    #expect(result.stdout.contains("load the Caddy config through Caddy's admin API"))
    #expect(result.calls.contains("caddy reload --config \(path)"))
    #expect(readText("\(path).pre-devsite") == original)
    #expect(!exists("\(path).bak"))
    let config = try #require(Json.parse(readText(path) ?? ""))
    #expect(config.value(at: ["apps", "http", "servers", "mine", "routes", "0", "@id"])?.text == "devsite.node.mine")
    #expect(config.value(at: ["apps", "http", "servers", "mine", "routes", "1", "match", "0", "host", "0"])?
        .text == "a.example")
    #expect(config.value(at: ["apps", "http", "servers", "mine", "errors"])?.stringify(indent: nil)
        .contains(pageText) == true)
    #expect(config.value(at: ["apps", "tls", "automation", "on_demand", "@id"])?.text == "devsite.ask")
    #expect(!result.stdout.contains("as JSON"))
    #expect(result.status == 0)
    #expect(machine.run(["setup", "--dry-run"]).stdout.contains("\(path) is already up to date; nothing to write."))
}

@Test func `a JSON config and caddy.run manual: the file edited, the reload handed to you, exit 1`(
) throws {
    let (machine, path) = try jsonMachine()
    machine.settings(["caddy": ["run": "manual"]])
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("+++ caddy.json"))
    #expect(!result.calls.contains { $0.hasPrefix("caddy reload") })
    #expect(result.stdout
        .contains("\nNext steps\n  Step 2 of 2: reload Caddy yourself, so it reads the files written above\n"))
    #expect(result.stdout.contains("\n     caddy reload --config \(path)\n"))
    #expect(result.stdout.contains("""
    ✗ Caddy has devsite's route for *.internal and *.localhost — no route names *.internal and *.localhost
          fix: do step 2 below

    """))
    #expect(!result.stdout.contains("as JSON"))
    #expect(result.status == 1)
}

@Test func `a config file that is not JSON: the setup prints the JSON, with the one-line answer, and leaves the file`(
) throws {
    let machine = Machine(caddyfile: "")
    try FileManager.default.removeItem(atPath: machine.devsiteDir)
    let yaml = "\(machine.prefix)/etc/caddy.yaml"
    write("apps: {}\n", to: yaml)
    try machine.adminAnswers(routes: [])
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(yaml) --adapter yaml")
    try machine.nodeAnswers(projects: [:])
    machine.caddyAnswers(routes: [])
    let result = machine.run(["setup"], typing: "y")
    #expect(readText(yaml) == "apps: {}\n")
    #expect(!exists(machine.devsiteDir))
    #expect(!result.calls.contains { $0.hasPrefix("caddy reload") })
    #expect(result.stdout.contains("Add devsite's route to your Caddy config, as JSON"))
    #expect(result.stdout.contains("  apps.http.servers — the routes go into your server that listens on :443:"))
    #expect(result.stdout.contains("the devsite node does not answer"))
    #expect(!result.stdout.contains(pageText))
    #expect(result.stdout.contains("fix: add the JSON below to your Caddy config, then run `bunx devsite doctor`"))
    #expect(result.status == 0)
}

private let apiPaths: [String: (Int, String)] = [
    "/config/apps/http/servers/mine/routes": (200, "{}"),
    "/config/apps/http/servers/mine/errors": (200, "{}"),
    "/config/apps/tls": (200, "{}"),
    "/config/apps/tls/automation/on_demand": (200, "{}"),
]

@Test func `a Caddy run with no --config: devsite's objects go through the admin API, with the restart note`(
) throws {
    let machine = Machine(caddyfile: "")
    try FileManager.default.removeItem(atPath: machine.devsiteDir)
    var paths = apiPaths
    paths["/config/"] = (200, json(["apps": ["http": ["servers": ["mine": ["listen": [":443"]]]]]]))
    try machine.adminAnswers(routes: [], extra: paths)
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run", pid: 4242)
    try machine.nodeAnswers()
    machine.caddyAnswers(routes: [])
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("add devsite's route to Caddy through its admin API"))
    #expect(result.stdout.contains("adds devsite's route first in server mine"))
    #expect(!result.stdout.contains("write "))
    #expect(!exists(machine.devsiteDir))
    #expect(result.stdout.contains(restartNote))
    let writes = machine.adminRequests.filter { !$0.hasPrefix("GET") }
    #expect(writes.map { $0.split(separator: " ").prefix(2).joined(separator: " ") } == [
        "PUT /config/apps/http/servers/mine/routes",
        "PUT /config/apps/http/servers/mine/errors",
        "PUT /config/apps/tls",
        "PUT /config/apps/tls/automation/on_demand",
    ])
    #expect(writes.count > 1 && writes[1].contains(pageText))
    #expect(!result.stdout.contains("as JSON"))
    #expect(result.status == 0)
}

@Test func `a Caddy run with --resume: no line about a restart`() throws {
    let machine = Machine(caddyfile: "")
    try machine.adminAnswers(routes: [], extra: ["/config/": (200, "null")])
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --resume")
    try machine.nodeAnswers()
    machine.caddyAnswers(routes: [])
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("adds a server devsite that listens on :443, with devsite's route"))
    #expect(!result.stdout.contains("a restart drops"))
    #expect(machine.adminRequests.allSatisfy { $0.hasPrefix("GET") })
}

@Test func `a Caddy config that turns persist off: the plan says a restart drops devsite's route`() throws {
    let machine = Machine(caddyfile: "")
    try machine.adminAnswers(routes: [], extra: ["/config/": (200, json(["admin": ["config": ["persist": false]]]))])
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --resume")
    try machine.nodeAnswers()
    machine.caddyAnswers(routes: [])
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("""
    Caddy's config turns admin.config.persist off: a restart drops devsite's route; \
    run bunx devsite init after each restart.
    """))
}

@Test func `a Caddy run with no --config and caddy.run manual: the setup prints the JSON and writes nothing to Caddy`(
) throws {
    let machine = Machine(caddyfile: "")
    try machine.adminAnswers(routes: [], extra: apiPaths)
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run", pid: 4242)
    machine.settings(["caddy": ["run": "manual"]])
    try machine.nodeAnswers()
    machine.caddyAnswers(routes: [])
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Add devsite's route to your Caddy config, as JSON"))
    #expect(machine.adminRequests.allSatisfy { $0.hasPrefix("GET") })
    #expect(result.status == 0)
}

@Test func `a JSON config and a stopped Caddy: the fix is a start of your own, not another run of the setup`() throws {
    let (machine, path) = try jsonMachine()
    machine.settings(["caddy": ["config": path]])
    machine.fake("ps", "exit 0")
    machine.env["DEVSITE_CADDY_ADMIN"] = closedUrl
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains(
        "✗ Caddy's admin API answers — no answer\n      fix: start Caddy the way you run it\n",
    ))
}

@Test func `a Caddy with no config file that holds devsite's route but serves no certificate: the fix is not a rerun`(
) throws {
    let machine = Machine(caddyfile: "")
    try machine.adminAnswers(routes: [nodeRoute()])
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --resume")
    try machine.nodeAnswers()
    machine.caddyAnswers(routes: [])
    machine.fake("openssl", "exit 1")
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("""
    — no certificate served for web.internal on 127.0.0.1:443
          fix: Caddy must hold port 443: `lsof -nP -iTCP:443 -sTCP:LISTEN` names the program that does
    """))
    #expect(result.stdout.contains("The setup changed nothing: no step fixes the red check above."))
    machine.fake("open", "exit 0")
    write("", to: "\(machine.home)/Library/Application Support/devsite/update-installed")
    #expect(!machine.run(["after-update"]).programs.contains("open"))
}

@Test func `a JSON config, a stopped Caddy, and caddy.run manual: the fix names the admin address and the setting`(
) throws {
    let (machine, path) = try jsonMachine()
    machine.settings(["caddy": ["config": path, "run": "manual"]])
    machine.fake("ps", "exit 0")
    machine.env["DEVSITE_CADDY_ADMIN"] = closedUrl
    #expect(machine.run(["setup", "--dry-run"]).stdout.contains("""
          fix: start Caddy the way you run it, with its admin API on \(closedUrl); caddy.run is manual in your devsite \
    settings, so init does not start Caddy
    """))
}
