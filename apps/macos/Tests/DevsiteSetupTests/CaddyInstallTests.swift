// `devsite doctor` over each kind of Caddy install: where Homebrew lives, how Caddy runs, and the settings that hand Caddy to the user.
import Foundation
import Testing

private func expectPathsUnder(_ stdout: String, _ prefix: String) {
    #expect(stdout.contains("Caddy: Homebrew at \(prefix)"))
    #expect(stdout.contains("Caddy config: \(prefix)/etc/Caddyfile (Homebrew's default)"))
    #expect(stdout.contains("devsite's Caddy config: \(prefix)/etc/devsite.d"))
    #expect(stdout.contains("Caddy log: \(prefix)/var/log/caddy.log"))
}

@Test(arguments: ["/opt/homebrew", "/usr/local"])
func `brew --prefix: doctor reads Caddy's paths under it`(brewPrefix: String) throws {
    let machine = Machine()
    try machine.nodeAnswers()
    machine.brew(prefix: brewPrefix)
    machine.env["DEVSITE_BREW_PREFIX"] = ""
    let result = machine.run()
    #expect(result.calls.contains("brew --prefix"))
    expectPathsUnder(result.stdout, brewPrefix)
}

@Test func `a running Caddy with another --config: doctor reads that config`() throws {
    let machine = Machine()
    let other = "\(machine.dir)/other/Caddyfile"
    write(setUpCaddyfile, to: other)
    try machine.adminAnswers(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.caddyProcess(
        "\(machine.prefix)/opt/caddy/bin/caddy run --config \(other) --adapter caddyfile", servicePid: 774,
    )
    let result = machine.run()
    #expect(result.stdout.contains("Caddy config: \(other) (the running Caddy's --config)"))
    #expect(result.stdout.contains("Service manager: brew services"))
    #expect(result.stdout.contains("Runs as: you (the running Caddy)"))
}

@Test func `a Caddy run by hand in a terminal: doctor names the foreground process`() throws {
    let machine = Machine()
    try machine.adminAnswers(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.caddyProcess("caddy run --config \(machine.caddyfile)", pid: 4242, ppid: 4000)
    #expect(machine.run().stdout.contains("Service manager: a foreground process (pid 4242)"))
}

@Test func `a Caddy that runs but its admin API does not answer: doctor names the admin option`() throws {
    let machine = Machine()
    try machine.nodeAnswers()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(machine.caddyfile)")
    let result = machine.run()
    #expect(result.stdout.contains("no answer at \(closedUrl), but Caddy runs (pid 774)"))
    #expect(result.stdout.contains(
        "fix: make Caddy's admin API listen on \(closedUrl): the admin option in \(machine.caddyfile)",
    ))
}

@Test func `a Caddy from outside Homebrew at /etc/caddy: doctor reads its config from the running Caddy's --config`(
) throws {
    let machine = Machine()
    try machine.nodeAnswers()
    machine.caddyProcess("/usr/local/bin/caddy run --config /etc/caddy/Caddyfile")
    let result = machine.run()
    #expect(result.stdout.contains("Caddy: an install devsite does not know"))
    #expect(result.stdout.contains("Caddy config: /etc/caddy/Caddyfile (the running Caddy's --config)"))
    #expect(result.stdout.contains("devsite's Caddy config: /etc/caddy/devsite.d"))
    #expect(!result.stdout.contains("devsite knows this machine's Caddy install"))
}

@Test func `a Caddy from outside Homebrew with no --config: doctor names caddy.config`() throws {
    let machine = Machine()
    try machine.nodeAnswers()
    machine.caddyProcess("/usr/local/bin/caddy run")
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ devsite knows this machine's Caddy install — Caddy runs from /usr/local/bin/caddy",
    ))
    #expect(result.stdout.contains(
        """
        fix: set caddy.config to the path of your main Caddy config in \(machine.home)/Library/Application \
        Support/devsite/config.json
        """,
    ))
    #expect(result.status == 1)
}

@Test func `a caddy put under the Homebrew prefix by hand: not Homebrew's`() throws {
    let machine = Machine()
    try FileManager.default.removeItem(atPath: "\(machine.prefix)/opt")
    try FileManager.default.removeItem(atPath: "\(machine.prefix)/bin/caddy")
    write("", to: "\(machine.prefix)/bin/caddy")
    try machine.nodeAnswers()
    machine.caddyProcess("\(machine.prefix)/bin/caddy run")
    let result = machine.run()
    #expect(result.stdout
        .contains(
            """
            Caddy: an install devsite does not know (Caddy runs from \(machine.prefix)/bin/caddy, which is not \
            Homebrew's Caddy
            """,
        ))
    #expect(result.status == 1)
}

@Test func `no Homebrew: doctor names caddy.config`() throws {
    let machine = Machine()
    try machine.nodeAnswers()
    machine.env["DEVSITE_BREW_PREFIX"] = ""
    let result = machine.run()
    #expect(result.stdout.contains("✗ devsite knows this machine's Caddy install — Homebrew is not on this machine"))
    #expect(result.stdout.contains("fix: set caddy.config"))
    #expect(result.status == 1)
}

@Test func `caddy.user root over a Caddy that runs as the user: doctor names the setting`() throws {
    let machine = Machine()
    try machine.adminAnswers(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(machine.caddyfile)")
    machine.settings(["caddy": ["user": "root"]])
    #expect(machine.run().stdout.contains("Runs as: root (the caddy.user setting)"))
}

@Test func `caddy.run manual and a stopped Homebrew Caddy: doctor names the setting`() throws {
    let machine = Machine()
    try machine.nodeAnswers()
    machine.settings(["caddy": ["run": "manual"]])
    let result = machine.run()
    #expect(result.stdout.contains(
        """
        fix: start Caddy the way you run it, with its admin API on \(closedUrl); caddy.run is manual in your devsite \
        settings, so init does not start Caddy\n
        """,
    ))
    #expect(!result.stdout.contains("fix: run `bunx devsite init`\n"))
    #expect(result.status == 1)
}

@Test func `no storage line and a root Caddy whose environment ps hides: doctor says devsite cannot read its storage`(
) throws {
    let machine = Machine(caddyfile: "")
    try machine.adminAnswers(
        routes: [nodeRoute()],
        extra: ["/pki/ca/local": (200, json(["root_certificate": Pki.shared.root]))],
    )
    try machine.nodeAnswers()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(machine.caddyfile)", user: "root")
    let result = machine.run()
    #expect(result.stdout.contains(
        "Caddy storage: not read by devsite (the running Caddy's data dir: Caddy runs as root)",
    ))
    #expect(result.stdout.contains("✓ that CA is trusted in the keychain — the CA Caddy's admin API gives"))
}

@Test func `no storage line and a running Caddy: doctor reads the running Caddy's data dir`() throws {
    let machine = Machine(caddyfile: "")
    try machine.adminAnswers(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(machine.caddyfile)")
    #expect(machine.run().stdout.contains(
        "Caddy storage: \(machine.home)/Library/Application Support/Caddy (the running Caddy's data dir)",
    ))
}

@Test func `a Caddy run with no --config: doctor names the admin API as where its config came from`() throws {
    let machine = Machine(caddyfile: "")
    try machine.adminAnswers(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run", pid: 4242)
    #expect(machine.run().stdout.contains(
        "Caddy config: none (Caddy runs (pid 4242) with no --config, so its config came through the admin API)",
    ))
}

@Test func `a Caddy run with no --config and caddy.run manual: doctor names the JSON init prints as the fix`() throws {
    let machine = Machine(caddyfile: "")
    try machine.adminAnswers(routes: [])
    try machine.nodeAnswers()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run", pid: 4242)
    machine.settings(["caddy": ["run": "manual"]])
    let result = machine.run()
    #expect(result.stdout.contains("✗ Caddy has devsite's route for *.internal and *.localhost"))
    #expect(result.stdout.contains("fix: run `bunx devsite init`, then add the JSON it prints to your Caddy config"))
    #expect(result.status == 1)
}

@Test func `a JSON config devsite reads: doctor reads its storage`() throws {
    let machine = Machine()
    let config = "\(machine.prefix)/etc/caddy.json"
    write(json(["storage": ["module": "file_system", "root": machine.storage]]), to: config)
    try machine.adminAnswers(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(config)", servicePid: 774)
    let result = machine.run()
    #expect(result.stdout.contains("Caddy storage: \(machine.storage) (the JSON config's storage)"))
    #expect(!result.stdout.contains("Caddyfile backups"))
    #expect(result.status == 0)
}

@Test(arguments: ["/opt/homebrew", "/usr/local"])
func `a PATH with no brew over SSH: doctor finds brew at Homebrew's default bin`(brewPrefix: String) throws {
    let machine = Machine()
    try machine.nodeAnswers()
    machine.brew(prefix: brewPrefix)
    machine.moveBrew(to: "\(brewPrefix)/bin/brew")
    machine.env["DEVSITE_BREW_PREFIX"] = ""
    let result = machine.run()
    #expect(result.calls.contains("brew --prefix"))
    expectPathsUnder(result.stdout, brewPrefix)
}
