// `devsite setup`'s install, start, and load of Caddy: Homebrew's Caddy or another install, a root Caddy under sudo, and caddy.run manual. The built program run over a scratch machine (Tests/DevsiteSetupTests/Machine.swift).
@testable import DevsiteCaddy
import DevsiteMachine
@testable import DevsiteSetup
import DevsiteSteps
import Foundation
import Testing

// MARK: - The install

@Test func `a running Caddy with another --config: the setup writes beside that config and reloads it`() throws {
    let machine = try caddyMachine()
    let other = Machine(caddyfile: userCaddyfile)
    other.staleRoute()
    machine.caddyProcess(
        "\(machine.prefix)/opt/caddy/bin/caddy run --config \(other.caddyfile) --adapter caddyfile",
        servicePid: 774,
    )
    let result = machine.run(["setup"], typing: "y")
    #expect(result.calls.contains("caddy reload --config \(other.caddyfile) --adapter caddyfile"))
    #expect(!result.calls.contains("brew services start caddy"))
    #expect(readText("\(other.devsiteDir)/node.caddy")?.hasPrefix("# devsite: the route") == true)
    #expect(result.status == 0)
}

@Test func `a Caddy that runs with its admin API down: the setup does not start a second Caddy`() throws {
    let machine = Machine(caddyfile: userCaddyfile)
    try machine.nodeAnswers()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(machine.caddyfile)", pid: 774)
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("but Caddy runs (pid 774)"))
    #expect(result.stdout.contains("fix: make Caddy's admin API listen on"))
    #expect(!result.calls.contains("brew services start caddy"))
    #expect(result.status == 0)
}

@Test func `a root Caddy: the write and the reload run in the one sudo call`() throws {
    let machine = try caddyMachine()
    machine.caddyRunsAs("root")
    machine.staleRoute()
    sudoRecords(machine)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout
        .contains("Step 1 of 2: write 1 file in \(machine.prefix)/etc, as the diff below shows  [sudo]"))
    #expect(result.stdout.contains("Step 2 of 2: load the Caddy config through Caddy's admin API  [sudo]"))
    let sudo = ("\n" + result.calls.joined(separator: "\n")).components(separatedBy: "\nsudo -p").dropFirst()
        .map { "sudo -p\($0)" }
    #expect(sudo.count == 1)
    #expect(sudo.first?.contains(/cp \S+devsite\.next\.\S+ \S+\/devsite\.d\/node\.caddy; \} \|\| failed=1/) == true)
    #expect(sudo.first?
        .contains("{ caddy reload --config \(machine.caddyfile) --adapter caddyfile; } || failed=1") == true)
    // The stand-in sudo runs nothing, and the files go into place only through it.
    #expect(readText("\(machine.devsiteDir)/node.caddy")?.hasPrefix("# an older devsite\n") == true)
    #expect(!result.calls.contains { $0.hasPrefix("caddy") && !$0.hasPrefix("caddy adapt") })
    #expect(result.status == 0)
}

@Test func `caddy.user root with Caddy stopped: start and wait for the admin API in the one sudo call`() throws {
    let machine = Machine(root: nil, caddyfile: userCaddyfile)
    try machine.nodeAnswers()
    machine.settings(["caddy": ["user": "root"]])
    sudoRecords(machine)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("start Caddy as root  [sudo]"))
    #expect(result.stdout.contains("  wait up to 5 s for Caddy's admin API\n"))
    #expect(!result.stdout.contains("sudo sh -c 'i=0"))
    let sudo = ("\n" + result.calls.joined(separator: "\n")).components(separatedBy: "\nsudo -p").dropFirst()
        .map { "sudo -p\($0)" }
    #expect(sudo.count == 1)
    #expect(sudo.first?.contains("{ brew services start caddy && sh -c 'i=0; until curl") == true)
    #expect(sudo.first?.contains("If you run Caddy another way, set caddy.run to \"manual\" in ") == true)
}

@Test func `a Caddy from outside Homebrew with --config: the setup writes beside that config and reloads it`() throws {
    let machine = try caddyMachine()
    machine.caddyProcess("/usr/local/bin/caddy run --config \(machine.caddyfile)")
    machine.staleRoute()
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("✓ Caddy is installed — an install devsite does not know"))
    #expect(result.calls.contains("caddy reload --config \(machine.caddyfile) --adapter caddyfile"))
    #expect(result.status == 0)
}

@Test func `a Caddy from outside Homebrew with no --config: a red check that names caddy.config, and no Caddy step`(
) throws {
    let machine = Machine(caddyfile: userCaddyfile)
    try machine.nodeAnswers()
    machine.caddyProcess("/usr/local/bin/caddy run")
    machine.brew(prefix: "/opt/homebrew")
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("""
    ✗ devsite knows this machine's Caddy install — Caddy runs from /usr/local/bin/caddy, \
    which is not Homebrew's Caddy, with no --config
    """))
    let settings = "\(machine.home)/Library/Application Support/devsite/config.json"
    #expect(result.stdout.contains("set caddy.config to the path of your main Caddy config in \(settings)"))
    #expect(result.stdout.contains("The setup changed nothing: no step fixes the red check above."))
}

@Test func `caddy.config gets an unknown install past the red check: the setup writes beside that config`() throws {
    let machine = try caddyMachine()
    machine.caddyProcess("/usr/local/bin/caddy run --config /somewhere/else")
    machine.settings(["caddy": ["config": machine.caddyfile]])
    machine.staleRoute()
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("✓ Caddy is installed — an install devsite does not know"))
    #expect(result.calls.contains("caddy reload --config \(machine.caddyfile) --adapter caddyfile"))
    #expect(result.status == 0)
}

@Test func `caddy.user root over a Caddy that runs as the user: the setup writes and reloads with sudo`() throws {
    let machine = try caddyMachine()
    machine.settings(["caddy": ["user": "root"]])
    machine.staleRoute()
    sudoRecords(machine)
    let result = machine.run(["setup"], typing: "y")
    let sudo = ("\n" + result.calls.joined(separator: "\n")).components(separatedBy: "\nsudo -p").dropFirst()
        .map { "sudo -p\($0)" }
    #expect(sudo.count == 1)
    #expect(sudo.first?.contains("caddy reload --config \(machine.caddyfile)") == true)
    #expect(result.status == 0)
}

// MARK: - caddy.run manual

@Test func `caddy.run manual: the setup writes the files, does not reload, and prints the reload command`() throws {
    let machine = try caddyMachine()
    try machine.caddyRuns(routes: [nodeRoute(), runtimeRoute])
    machine.settings(["caddy": ["run": "manual"]])
    machine.staleRoute()
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 2 of 2: reload Caddy yourself, so it reads the files written above"))
    #expect(result.stdout.contains("caddy.run is manual in your devsite settings, so init does not reload it"))
    #expect(afterRun(result)
        .contains("– Caddy has devsite's route for *.internal and *.localhost — waits on step 2 below"))
    let next = result.stdout.components(separatedBy: "\nNext steps\n").last ?? ""
    #expect(next.hasPrefix("  Step 2 of 2: reload Caddy yourself, so it reads the files written above\n"))
    let drop = try #require(next.range(of: "drops the route for api.example.internal"))
    let command = try #require(next
        .range(of: "\n     caddy reload --config \(machine.caddyfile) --adapter caddyfile\n"))
    #expect(drop.lowerBound < command.lowerBound)
    #expect(!result.stdout.contains("\nStep 2 of 2:"))
    #expect(!result.stdout.contains("From now on"))
    #expect(!result.calls.contains { $0.hasPrefix("caddy") && !$0.hasPrefix("caddy adapt") })
    #expect(readText("\(machine.devsiteDir)/node.caddy")?.hasPrefix("# devsite: the route") == true)
    #expect(result.status == 0)
}

@Test func `caddy.run manual and a stopped Homebrew Caddy: no brew services, the start handed to you, exit 1`() throws {
    let machine = Machine(caddyfile: userCaddyfile)
    try machine.nodeAnswers()
    machine.settings(["caddy": ["run": "manual"]])
    let result = machine.run(["setup"])
    #expect(!result.calls.contains { $0.hasPrefix("brew services") && !$0.hasPrefix("brew services info") })
    #expect(result.stdout.contains("start Caddy yourself, so it reads devsite's files"))
    #expect(result.stdout.contains("caddy.run is manual in your devsite settings, so init does not start it"))
    #expect(!result.stdout.contains("Apply these changes?"))
    #expect(!result.stdout.contains("\nStep 1 of 1:"))
    #expect(afterRun(result).contains("✗ Caddy's admin API answers — no answer\n      fix: do step 1 below\n"))
    #expect(result.stdout.contains("\nNext steps\n  Step 1 of 1: start Caddy yourself, so it reads devsite's files\n"))
    #expect(result.stdout.contains("\n     make Caddy's admin API answer on http://127.0.0.1:"))
    #expect(result.status == 1)
}

// MARK: - The admin API wait

@Test func `the wait for Caddy's admin API: an answer passes, and no listener gives up after the wait`() async throws {
    let admin = try HttpStandIn([:])
    defer { admin.stop() }
    let answers = Context(env: ["DEVSITE_CADDY_ADMIN": admin.url, "DEVSITE_CADDY_WAIT_MS": "1000"], cwd: "/")
    #expect(await answers.waitForCaddyAdmin())
    let start = Date()
    let none = Context(env: ["DEVSITE_CADDY_ADMIN": closedUrl, "DEVSITE_CADDY_WAIT_MS": "600"], cwd: "/")
    #expect(await !none.waitForCaddyAdmin())
    #expect(Date().timeIntervalSince(start) >= 0.6)
}
