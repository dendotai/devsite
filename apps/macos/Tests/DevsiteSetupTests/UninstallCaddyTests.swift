// `devsite uninstall` scenarios for devsite's objects in a JSON config and in a live config with no file, an admin API that does not answer, caddy.run manual, and the Caddy plan with no terminal. The built program runs over the scratch machine of Tests/DevsiteSetupTests/UninstallMachine.swift.
@testable import DevsiteCaddy
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

private let userRoute = #"{"match":[{"host":["app.localhost"]}],"handle":[{"handler":"file_server"}]}"#
private let userPolicy = #"{"subjects":["app.localhost"],"issuers":[{"module":"internal"}]}"#

/// devsite's object as the setup tags it; its content does not matter to uninstall.
private func tagged(_ tag: String) -> String {
    #"{"@id":"\#(tag)","handle":[{"handler":"static_response"}]}"#
}

/// devsite's objects as the setup tags them, beside objects of the user's own, in the order Caddy keeps them; extraServer: one more server in apps.http.servers.
private func jsonConfig(extraServer: String = "") -> String {
    let srv0 = #"{"listen":[":443"],"routes":[\#(tagged("devsite.node.srv0")),\#(userRoute)],"#
        + #""errors":{"routes":[\#(tagged("devsite.errors.srv0"))]}}"#
    let tls = #"{"automation":{"policies":[{"@id":"devsite.tls","on_demand":true},\#(userPolicy)],"#
        + #""on_demand":{"@id":"devsite.ask","permission":{"module":"http"}}}}"#
    return #"{"apps":{"http":{"servers":{"srv0":\#(srv0)\#(extraServer)}},"tls":\#(tls)}}"#
}

/// The JSON text as JSON.stringify(config, null, "\t") writes it, as a config file of the user's own.
private func tabIndented(_ text: String) -> String {
    (Json.parse(text)?.stringify(indent: "\t") ?? "") + "\n"
}

private func parsed(_ text: String) -> NSObject? {
    try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) as? NSObject
}

private func value(_ text: String, at path: [String]) -> NSObject? {
    var node: Any? = parsed(text)
    for key in path {
        node = (node as? [String: Any])?[key]
    }
    return node as? NSObject
}

@Test func `uninstall deletes the devsite objects from a JSON config file, after a diff and a y, then reloads it`(
) throws {
    let devsite = try UninstallMachine(DevsiteParts(caddyfile: "", devsiteFiles: false))
    let file = "\(devsite.machine.prefix)/etc/caddy.json"
    write(tabIndented(jsonConfig()), to: file)
    try devsite.adminHolds(jsonConfig())
    devsite.caddyRuns(config: file)
    let result = devsite.uninstall()
    #expect(result.status == 0)
    let plan = before(caddyQuestion, in: afterOwnFiles(result.stdout))
    #expect(plan.contains(/^-\s+"@id": "devsite\.node\.srv0",$/.anchorsMatchLineEndings()))
    let left = readText(file) ?? ""
    #expect(!left.contains("\"devsite."))
    #expect(value(left, at: ["apps", "http", "servers", "srv0", "routes"]) == parsed("[\(userRoute)]"))
    #expect(value(left, at: ["apps", "tls", "automation", "policies"]) == parsed("[\(userPolicy)]"))
    #expect(left.hasPrefix("{\n\t\"apps\""))
    #expect(result.calls.contains("caddy reload --config \(file)"))
}

@Test func `uninstall deletes the devsite objects from a live config with no file through Caddy's admin API`() throws {
    let devsite = try UninstallMachine(DevsiteParts(caddyfile: "", devsiteFiles: false))
    let server = #"{"listen":[":8443"],"routes":[\#(tagged("devsite.node.devsite"))],"#
        + #""errors":{"routes":[\#(tagged("devsite.errors.devsite"))]}}"#
    try devsite.adminHolds(jsonConfig(extraServer: #","devsite":\#(server)"#))
    devsite.caddyRuns(config: nil)
    let result = devsite.uninstall()
    #expect(result.status == 0)
    let plan = before(caddyQuestion, in: afterOwnFiles(result.stdout))
    #expect(plan.contains("deletes devsite's route in server srv0 (devsite.node.srv0)"))
    #expect(plan.contains("deletes the server devsite, which init added"))
    // Each request as the stand-in logs it: method, path, and an empty body. Caddy's admin API deletes what each
    // path names; the server goes first, then each tag in document order, which leaves srv0 with the user's route.
    #expect(devsite.machine.adminRequests.filter { !$0.hasPrefix("GET ") } == [
        "DELETE /config/apps/http/servers/devsite ",
        "DELETE /id/devsite.node.srv0 ",
        "DELETE /id/devsite.errors.srv0 ",
        "DELETE /id/devsite.tls ",
        "DELETE /id/devsite.ask ",
    ])
    #expect(!result.programs.contains("caddy"))
}

@Test func `uninstall cannot read a live config whose admin API does not answer, and exits 1`(
) throws {
    let devsite = try bareMachine()
    devsite.caddyRuns(config: nil)
    let result = devsite.uninstall([])
    #expect(result.status == 1)
    #expect(!result.stdout.contains("Nothing to remove"))
    #expect(result.stderr.contains("Caddy's admin API at \(closedUrl) does not answer"))
    #expect(result.stderr.contains("uninstall leaves your Caddy config as it is."))
}

@Test func `uninstall asks nothing about Caddy's Homebrew service when caddy.run is manual`() throws {
    let devsite = try UninstallMachine()
    devsite.machine.settings(["caddy": ["run": "manual"]])
    devsite.withBrew()
    let result = devsite.uninstall()
    #expect(result.status == 0)
    #expect(!result.stdout.contains(brewQuestions[0]))
    #expect(result.stdout.contains(brewQuestions[1]))
    #expect(devsite.brewCalls(result) == [])
}

@Test func `uninstall hands the reload to the user when caddy.run is manual`() throws {
    let devsite = try UninstallMachine()
    devsite.machine.settings(["caddy": ["run": "manual"]])
    devsite.caddyRuns()
    let result = devsite.uninstall()
    #expect(result.status == 0)
    #expect(result.stdout.contains("""

    Next steps
      Step 3 of 3: reload Caddy yourself, so it stops serving devsite's route
         caddy.run is manual in your devsite settings, so uninstall does not reload it

    """))
    #expect(result.stdout.contains("\n     caddy reload --config \(devsite.machine.caddyfile) --adapter caddyfile\n"))
    #expect(result.stdout.contains("Do the next steps above to remove devsite's part of your Caddy config."))
    #expect(!result.stdout.contains("devsite's part of your Caddy config is removed."))
    #expect(!result.programs.contains("caddy"))
    #expect(devsite.caddyfileText == "\n")
}

@Test func `uninstall with no terminal prints the Caddy plan and its diff, and changes nothing`() throws {
    let devsite = try caddyConfigOnly()
    let previous = devsite.caddyfileText
    let result = devsite.uninstallWithNoTerminal()
    #expect(result.status == 1)
    #expect(result.stdout.contains("Your Caddy config"))
    #expect(result.stdout.contains("-import devsite.d/*.caddy # devsite"))
    #expect(devsite.caddyfileText == previous)
}
