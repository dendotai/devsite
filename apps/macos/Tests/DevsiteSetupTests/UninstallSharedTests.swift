// `devsite uninstall` scenarios for what the user or other machines also use: the split DNS route, the trust in Caddy's local CA, and Caddy and dnsmasq from Homebrew. The built program runs over the scratch machine of Tests/DevsiteSetupTests/UninstallMachine.swift.
import DevsiteMachine
@testable import DevsiteSetup
import DevsiteSteps
import Foundation
import Testing

private let otherMachine = "Mac mini"
private let secretRead = "security find-generic-password -s devsite -a tailscale-oauth-client-secret -w"

/// This machine's node is the one uninstall stops; the other machine's node answers it, or, stopped, refuses.
private func machineWithRoute(_ parts: DevsiteParts, otherAnswers: Bool) throws -> UninstallMachine {
    var withRoute = parts
    withRoute.route = [tailscaleIp]
    let state = otherAnswers ? "same-protocol" : "refused"
    withRoute.peers = [["machine": otherMachine, "ip": otherTailscaleIp, "port": 47380, "state": state]]
    return try UninstallMachine(withRoute)
}

@Test func `uninstall on the last machine deletes the split DNS route on a y, before the steps remove the secret`(
) throws {
    let devsite = try machineWithRoute(DevsiteParts(), otherAnswers: false)
    let result = devsite.uninstall()
    #expect(result.status == 0)
    let part = from("The split DNS route", in: result.stdout)
    #expect(before(routeQuestion, in: part).contains(tailscaleIp))
    #expect(devsite.api.currentRoute == nil)
    #expect(devsite.api.clearCount == 1)
    #expect(result.stdout.contains("The internal split DNS route is deleted."))
    #expect(!devsite.secretKept)
    let plan = try #require(result.stdout.range(of: removeQuestion))
    let question = try #require(result.stdout.range(of: routeQuestion))
    #expect(question.lowerBound > plan.lowerBound)
    #expect(result.stdout.range(of: "Step 1 of 4:", range: question.upperBound ..< result.stdout.endIndex) != nil)
    let calls = result.calls
    let cleared = try #require(calls.firstIndex(of: "tailscale-api PATCH /api/v2/tailnet/-/dns/split-dns"))
    let unregister = try #require(calls.firstIndex { $0.hasSuffix("--args unregister") })
    let deleted = try #require(calls.firstIndex { $0.hasPrefix("security delete-generic-password") })
    #expect(cleared < unregister)
    #expect(cleared < deleted)
    #expect(!calls.contains(secretRead))
}

@Test func `a secret stored before devsite.app stored it: uninstall reads it with security and deletes the route`(
) throws {
    let devsite = try machineWithRoute(DevsiteParts(oldSecret: true), otherAnswers: false)
    let result = devsite.uninstall()
    #expect(result.status == 0)
    // devsite.app's own read of the secret it stored does not run.
    #expect(!result.programs.contains("keychain"))
    #expect(result.calls.contains(secretRead))
    #expect(devsite.api.currentRoute == nil)
    #expect(devsite.api.clearCount == 1)
    #expect(result.stdout.contains("The internal split DNS route is deleted."))
}

@Test func `uninstall on the last machine answered n at the route question leaves the route`() throws {
    let devsite = try machineWithRoute(DevsiteParts(), otherAnswers: false)
    let result = devsite.uninstall(["y", "n", "y"])
    #expect(result.status == 0)
    #expect(result.stdout.contains(routeQuestion))
    #expect(devsite.api.currentRoute == [tailscaleIp])
    #expect(result.stdout.contains("The internal split DNS route stays."))
}

@Test func `uninstall leaves the split DNS route to the takeover and asks nothing when another machine's node answers`(
) throws {
    let devsite = try machineWithRoute(DevsiteParts(), otherAnswers: true)
    let result = devsite.uninstall()
    #expect(result.status == 0)
    #expect(!result.stdout.contains(routeQuestion))
    #expect(result.stdout.contains("\(otherMachine)'s node answers, so it takes over the split DNS route."))
    #expect(devsite.api.clearCount == 0)
}

@Test func `uninstall says it leaves the route when Tailscale's API gives no answer, and names the admin console`(
) throws {
    let devsite = try machineWithRoute(DevsiteParts(), otherAnswers: false)
    devsite.api.goDown()
    let result = devsite.uninstall()
    #expect(result.status == 0)
    #expect(!result.stdout.contains(routeQuestion))
    #expect(result.stdout.contains(
        "devsite could not read the split DNS route from Tailscale's API, so it leaves the route.",
    ))
    #expect(result.stdout.contains("https://login.tailscale.com/admin/dns"))
}

@Test func `uninstall with no stored secret prints no Trust credentials page link`() throws {
    let devsite = try UninstallMachine(DevsiteParts(secret: false))
    #expect(!devsite.uninstall().stdout.contains(trustCredentialsUrl))
}

@Test func `uninstall asks before sudo caddy untrust, keeps the trust on Enter, and never deletes the CA files`(
) throws {
    let devsite = try UninstallMachine(DevsiteParts(dnsmasq: false))
    devsite.trustsCa()
    let result = devsite.uninstall()
    #expect(result.status == 0)
    #expect(result.stdout.contains(trustQuestion))
    #expect(result.stdout.contains("This machine still trusts Caddy's local CA."))
    #expect(!result.programs.contains("sudo"))
}

@Test func `uninstall answered y at the CA question runs sudo caddy untrust on the root, and keeps the file`(
) throws {
    let devsite = try UninstallMachine(DevsiteParts(dnsmasq: false))
    devsite.trustsCa()
    let result = devsite.uninstall(["y", "y", "y"])
    #expect(result.status == 0)
    let root = "\(devsite.machine.storage)/pki/authorities/local/root.crt"
    #expect(devsite.sudoScripts == [rootScript([[["caddy", "untrust", "--cert", root]]])])
    // sudo keeps the caller's PATH, which has no Homebrew directory over SSH.
    #expect(readText(devsite.sudoPathFile)?
        .contains("\(devsite.machine.systemRoot)/opt/homebrew/bin") == true)
    #expect(FileManager.default.fileExists(atPath: root))
    #expect(result.stdout.contains("This machine no longer trusts Caddy's local CA."))
}

@Test func `uninstall asks once for each Homebrew item, and Enter keeps each one`() throws {
    let devsite = try UninstallMachine()
    devsite.withBrew()
    let result = devsite.uninstall()
    #expect(result.status == 0)
    let asked = brewQuestions.map { result.stdout.range(of: $0)?.lowerBound }
    #expect(!asked.contains(nil))
    let found = asked.compactMap(\.self)
    #expect(found == found.sorted())
    for question in brewQuestions {
        #expect(result.stdout.components(separatedBy: question).count == 2)
    }
    #expect(devsite.brewCalls(result) == [])
}

@Test func `uninstall answered y at each Homebrew question stops the service, then uninstalls Caddy and dnsmasq`(
) throws {
    let devsite = try UninstallMachine()
    devsite.withBrew()
    let result = devsite.uninstall(["y", "y", "y", "y", "y"])
    #expect(result.status == 0)
    #expect(devsite.brewCalls(result) == [
        "brew services stop caddy",
        "brew uninstall caddy",
        "brew uninstall dnsmasq",
    ])
}

@Test func `uninstall asks nothing about a Homebrew item that is not installed`() throws {
    let devsite = try UninstallMachine(DevsiteParts(installed: false))
    let result = devsite.uninstall()
    for question in brewQuestions {
        #expect(!result.stdout.contains(question))
    }
}

@Test func `uninstall run again after devsite's files are gone still asks the CA and Homebrew questions that apply`(
) throws {
    let devsite = try bareMachine()
    devsite.trustsCa()
    let result = devsite.uninstall([])
    #expect(result.status == 0)
    #expect(!result.stdout.contains("Nothing to remove"))
    #expect(result.stdout.contains("devsite has no files on this machine."))
    #expect(result.stdout.contains(trustQuestion))
    #expect(result.stdout.contains(brewQuestions[1]))
    #expect(devsite.brewCalls(result) == [])
}

@Test func `uninstall with no terminal on a machine with nothing of devsite's asks nothing and exits 0`() throws {
    let devsite = try bareMachine()
    let result = devsite.uninstallWithNoTerminal()
    #expect(result.status == 0)
    #expect(result.stdout.contains("Nothing to remove: devsite has no files on this machine."))
}
