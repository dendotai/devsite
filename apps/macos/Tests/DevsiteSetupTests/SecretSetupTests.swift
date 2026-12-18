// `devsite setup`'s Tailscale secret steps (#110, #180): the prompt that shows nothing typed, `--tailscale-secret -`, the store through devsite.app with the secret on stdin, `security unlock-keychain` for a locked Keychain, the move of a secret stored before #180, and the route the node reports.
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

private let secretLabel = """
the login Keychain holds the Tailscale OAuth client secret, so the devsite node can write the split DNS route
"""
private let secretStep = """
store the Tailscale OAuth client secret in the login Keychain, so the devsite node writes the split DNS route
"""
private let limitStep = "store the Tailscale OAuth client secret again, so only devsite.app reads it with no prompt"
private let secretPrompt = "Tailscale OAuth client secret: "

private func route(_ answer: [String: String]) -> [String: (Int, String)] {
    ["/route": (200, json(answer))]
}

/// A set-up machine with devsite's dnsmasq running, Tailscale as `net` gives it, and a node that answers `POST /route` with `routeAnswer`.
private func secretMachine(
    _ net: DnsNet = DnsNet(route: []), secret: Bool = false, old: Bool = false, locked: Bool = false,
    fails: Bool = false, routeAnswer: [String: (Int, String)] = route(["role": "main", "ip": tailscaleIp]),
) throws -> Machine {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(extra: routeAnswer)
    machine.brewInstalls()
    machine.dnsmasqInstalled()
    machine.dnsmasqFiles(tailscaleIp)
    machine.tailnet(net)
    machine.keychain(StandInKeychain(secret: secret, old: old, locked: locked, fails: fails))
    machine.sudoRunsScript()
    machine.env["DEVSITE_DNSMASQ_WAIT_MS"] = "0"
    machine.env["DEVSITE_ROUTE_WAIT_MS"] = "0"
    return machine
}

/// The secret never shows in the output or as an argument of a program the setup ran.
private func expectSecretHidden(_ result: Run) {
    #expect(!result.stdout.contains(testSecret))
    #expect(!result.calls.contains { $0.contains(testSecret) })
}

@Test func `no secret: --dry-run names the step that asks for it, and asks nothing`() throws {
    let machine = try secretMachine()
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("Step 1 of 1: \(secretStep)  [manual]"))
    #expect(result.stdout.contains("Create a Tailscale OAuth client: \(trustCredentialsUrl)"))
    #expect(!result.calls.contains { $0.hasPrefix("store-secret") })
    #expect(result.status == 0)
}

@Test func `the secret typed at the prompt goes to devsite.app on stdin, and the node writes this machine's IP`(
) throws {
    let machine = try secretMachine()
    let result = machine.run(["setup"], input: Input(keys: [(secretPrompt, "\(testSecret)\r")]))
    #expect(!result.stdout.contains(applyPrompt))
    #expect(result.stdout.contains("\(secretPrompt)\n"))
    #expect(readText(machine.storedSecret) == "\(testSecret)\n")
    #expect(result.calls.contains("store-secret store-secret"))
    expectSecretHidden(result)
    #expect(result.stdout.contains("  Stored in the login Keychain.\n"))
    #expect(result.stdout.contains("  The split DNS route for .internal names this machine (\(tailscaleIp)).\n"))
    #expect(machine.nodeRequests.contains("POST /route "))
    #expect(result.stdout.contains("✓ \(secretLabel)"))
    #expect(result.status == 0)
}

@Test func `a locked login Keychain: the setup runs security unlock-keychain, then stores the secret`() throws {
    let machine = try secretMachine(locked: true)
    let result = machine.run(["setup"], input: Input(keys: [(secretPrompt, "\(testSecret)\r")]))
    #expect(result.calls.filter { $0.hasPrefix("store-secret") || $0 == "security unlock-keychain" } == [
        "store-secret store-secret", "security unlock-keychain", "store-secret store-secret",
    ])
    #expect(result.stdout.contains("`security unlock-keychain` asks for your login password"))
    // A terminal hands its input to one process group; a program in another group is stopped when it reads the password.
    #expect(result.calls.contains("unlock-keychain group shared"))
    #expect(readText(machine.storedSecret) == "\(testSecret)\n")
    #expect(result.stdout.contains("  Stored in the login Keychain.\n"))
    #expect(result.status == 0)
}

@Test func `a secret stored before devsite.app stored it: deleted, then stored again by devsite.app`() throws {
    let machine = try secretMachine(old: true)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 1: \(limitStep)"))
    #expect(!result.stdout.contains(secretPrompt))
    expectSecretHidden(result)
    let deleted = try #require(result.calls
        .firstIndex(of: "security delete-generic-password -s devsite -a tailscale-oauth-client-secret"))
    let stored = try #require(result.calls.lastIndex(of: "store-secret store-secret"))
    #expect(stored > deleted)
    #expect(result.stdout.contains("  Stored in the login Keychain.\n"))
    #expect(result.stdout.contains("  The split DNS route for .internal names this machine (\(tailscaleIp)).\n"))
    #expect(result.stdout.contains("✓ \(secretLabel)"))
    #expect(result.status == 0)
}

@Test func `devsite.app fails to store the secret: security stores it the old way, on stdin, and the setup says so`(
) throws {
    let machine = try secretMachine(old: true, fails: true)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.calls.contains("security -i"))
    expectSecretHidden(result)
    #expect(result.stderr.contains("""
    devsite.app could not store the secret, so it stays in the login Keychain the old way, which any program reads
    """))
    #expect(!result.stdout.contains("Stored in the login Keychain."))
    #expect(result.status == 1)
}

@Test func `a typed value that is no OAuth client secret asks again, and an empty line skips the step`() throws {
    let machine = try secretMachine()
    let result = machine.run(["setup"], input: Input(keys: [(secretPrompt, "k123CNTRL\r"), (secretPrompt, "\r")]))
    #expect(result.stdout.contains(
        "That doesn't look like an OAuth client secret. It should start with tskey-client-.",
    ))
    #expect(result.stdout.components(separatedBy: secretPrompt).count == 3)
    #expect(result.stdout.contains(
        "Skipped. This machine won't write the .internal route until you add the secret.",
    ))
    #expect(!result.stdout.contains("it ran and this is still red"))
    #expect(!result.calls.contains { $0.hasPrefix("store-secret") })
}

@Test func `no secret and no terminal: the setup says to run it in a terminal, and changes nothing`() throws {
    let machine = try secretMachine()
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("Run `bunx devsite init` in a terminal to be guided through it."))
    #expect(!result.calls.contains { $0.hasPrefix("store-secret") })
    #expect(result.status == 0)
}

@Test func `--tailscale-secret - reads the secret from stdin and stores it, over a stored one`() throws {
    let machine = try secretMachine(
        DnsNet(), secret: true, routeAnswer: route([
            "role": "follower",
            "machine": otherTailscaleIp,
            "ip": otherTailscaleIp,
        ]),
    )
    let result = machine.run(
        ["setup", "--tailscale-secret", "-"], input: Input(piped: "\(testSecret)\n", keys: [(applyPrompt, "y")]),
    )
    #expect(result.stdout.contains("Step 1 of 1: \(secretStep)"))
    #expect(result.stdout.contains("\(applyPrompt) [Y/n] y"))
    #expect(result.stdout.contains("  Stored in the login Keychain.\n"))
    #expect(result.stdout.contains("""
      The split DNS route for .internal names \(otherTailscaleIp), which is none of your machines; this machine \
    takes it over in about 6 s if no node answers there.
    """))
    expectSecretHidden(result)
    #expect(result.status == 0)
}

@Test func `--tailscale-secret - stores the secret while Tailscale is down`() throws {
    let machine = try secretMachine()
    machine.fake("tailscale", "exit 1")
    let result = machine.run(
        ["setup", "--tailscale-secret", "-"], input: Input(piped: "\(testSecret)\n", keys: [(applyPrompt, "y")]),
    )
    #expect(readText(machine.storedSecret) == "\(testSecret)\n")
    #expect(result.stdout.contains("  Stored in the login Keychain.\n"))
}

@Test func `--tailscale-secret - with no secret on stdin, a keyboard there, or --ca - beside it, changes nothing`(
) throws {
    let machine = try secretMachine(DnsNet(), secret: true)
    let junk = machine.run(["setup", "--tailscale-secret", "-"], input: Input(piped: "hello\n"))
    #expect(junk.stderr == """
    standard input needs one Tailscale OAuth client secret, which starts with tskey-client-; nothing changed.

    """)
    #expect(junk.status == 1)
    let keyboard = machine.run(["setup", "--tailscale-secret", "-"], input: Input(keys: [(applyPrompt, "y")]))
    #expect(keyboard.stderr == """
    --tailscale-secret - reads the secret from standard input. Pipe it in, for example from your password manager's \
    command line.

    """)
    #expect(keyboard.status == 1)
    let both = machine.run(["setup", "--tailscale-secret", "-", "--ca", "-"], input: Input(piped: "\(testSecret)\n"))
    #expect(both.stderr == "--ca - and --tailscale-secret - both read standard input: run init once for each\n")
    #expect(both.status == 1)
    let value = machine.run(["setup", "--tailscale-secret", testSecret])
    #expect(value.stderr.contains("--tailscale-secret takes only -, which reads the secret from standard input"))
    for result in [junk, keyboard, both, value] {
        #expect(!result.calls.contains { $0.hasPrefix("store-secret") })
    }
}

@Test(arguments: [
    (["role": "follower", "machine": "Mac mini", "ip": otherTailscaleIp],
     "  The split DNS route for .internal names Mac mini (\(otherTailscaleIp)); "
         + "another machine takes it over when Mac mini goes.\n"),
    (["role": "no-secret"], "  The devsite node reads no secret from the login Keychain; its log: "),
    (["role": "unknown", "why": "Tailscale's API gave no answer"],
     "  The devsite node did not write the route: Tailscale's API gave no answer. Its log: "),
])
func `a piped secret: the setup reports the route the node names`(answer: [String: String], line: String) throws {
    let machine = try secretMachine(DnsNet(), secret: true, routeAnswer: route(answer))
    let result = machine.run(
        ["setup", "--tailscale-secret", "-"], input: Input(piped: "\(testSecret)\n", keys: [(applyPrompt, "y")]),
    )
    #expect(result.stdout.contains(line))
}

@Test func `a node that does not answer the route: the setup says so and names the node's log`() throws {
    let machine = try secretMachine(DnsNet(), secret: true, routeAnswer: [:])
    let result = machine.run(
        ["setup", "--tailscale-secret", "-"], input: Input(piped: "\(testSecret)\n", keys: [(applyPrompt, "y")]),
    )
    #expect(result.stdout
        .contains("  The devsite node did not answer; its log: \(machine.home)/Library/Logs/devsite/node.log\n"))
}

@Test func `a piped secret on a fresh machine: the route report follows the sudo step that starts dnsmasq`() throws {
    let machine = try secretMachine(DnsNet(route: [], dig: nil, digAfter: tailscaleIp, loaded: false))
    try FileManager.default.createDirectory(
        atPath: (machine.dnsmasqPlist as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
    )
    try FileManager.default.removeItem(atPath: machine.dnsmasqConf)
    let result = machine.run(
        ["setup", "--tailscale-secret", "-"], input: Input(piped: "\(testSecret)\n", keys: [(applyPrompt, "y")]),
    )
    let out = result.stdout
    let stored = try #require(out.range(of: "Stored in the login Keychain."))
    let sudo = try #require(out.range(of: "run devsite's dnsmasq on \(tailscaleIp)  [sudo]", options: .backwards))
    let report = try #require(out.range(of: "  The split DNS route for .internal names this machine (\(tailscaleIp))."))
    #expect(stored.lowerBound < sudo.lowerBound)
    #expect(sudo.lowerBound < report.lowerBound)
    #expect(out.components(separatedBy: "The split DNS route for .internal names").count == 2)
}

@Test func `the setup waits for Tailscale to hand this machine its new route before the checks after the run`() throws {
    let machine = try secretMachine(DnsNet())
    machine.env["DEVSITE_ROUTE_WAIT_MS"] = "5000"
    // `tailscale dns status` lists this machine's route from its third call after the store on, as Tailscale hands it out within seconds.
    let calls = "\(machine.dir)/dns-calls"
    let script = (try? String(contentsOfFile: "\(machine.bin)/tailscale", encoding: .utf8)) ?? ""
    machine.fake("tailscale", """
    if [ "$1 $2" = "dns status" ]; then
      [ -s '\(machine.storedSecret)' ] && echo >> '\(calls)'
      [ -s '\(machine.storedSecret)' ] && [ "$(/usr/bin/wc -l < '\(calls)')" -ge 3 ] \
        || { echo 'Split DNS Routes:'; exit 0; }
    fi
    \(script.split(separator: "\n").dropFirst(2).joined(separator: "\n"))
    """)
    let result = machine.run(
        ["setup", "--tailscale-secret", "-"], input: Input(piped: "\(testSecret)\n", keys: [(applyPrompt, "y")]),
    )
    #expect(result.stdout
        .contains(
            "✓ the Tailscale split DNS route for .internal points to a machine whose node answers "
                + "(this machine, \(tailscaleIp))",
        ))
}

@Test func `a Keychain that stays locked: the secret stored the old way stays, and the step fails`() throws {
    let machine = try secretMachine(old: true)
    machine.keychain(StandInKeychain(old: true, locked: true, stayLocked: true))
    let result = machine.run(["setup"], typing: "y")
    #expect(result.calls.contains("security unlock-keychain"))
    #expect(!result.calls.contains { $0.hasPrefix("security delete-generic-password") })
    #expect(exists("\(machine.dir)/old-secret"))
    #expect(result.stderr.contains("the login Keychain is still locked, so the secret was not stored; nothing changed"))
    #expect(result.status == 1)
}

/// A secret devsite.app stored, while the node answers that it reads none: another build of devsite.app stored it, and only that build reads it with no prompt.
private func machineWhoseNodeReadsNoSecret() throws -> Machine {
    let machine = try secretMachine(DnsNet(), secret: true)
    try machine.nodeAnswers(
        projects: ["web": [:]], status: ["route": ["role": "no-secret"]], peers: [],
        extra: route(["role": "main", "ip": tailscaleIp]), whileUp: false,
    )
    return machine
}

@Test func `a secret another build of devsite.app stored, which the node cannot read: doctor's check is red`() throws {
    let result = try machineWhoseNodeReadsNoSecret().run()
    #expect(result.stdout.contains(
        "✗ \(secretLabel) — another build of devsite.app stored it, so the devsite node cannot read it",
    ))
    #expect(result.status == 1)
}

@Test func `a secret the node cannot read: the setup asks for it again`() throws {
    let result = try machineWhoseNodeReadsNoSecret().run(["setup", "--dry-run"])
    #expect(result.stdout.contains("\(secretStep)  [manual]"))
}
