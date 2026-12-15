// `devsite doctor` scenarios, one per check, green and red: the built program run over a scratch machine (Tests/DevsiteSetupTests/Machine.swift).
import Foundation
import Testing

private let tick = "✓"

@Test func `a set-up machine: every check is green, exit 0, nothing written, no sudo`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let before = machine.snapshot()
    let result = machine.run()
    #expect(result.stdout.contains("Caddy: Homebrew at \(machine.prefix)"))
    #expect(result.stdout.contains("Caddy config: \(machine.caddyfile) (the running Caddy's --config)"))
    #expect(result.stdout.contains("devsite's Caddy config: \(machine.prefix)/etc/devsite.d"))
    #expect(result.stdout.contains("Caddy log: \(machine.prefix)/var/log/caddy.log"))
    #expect(result.stdout.contains("Service manager: brew services"))
    #expect(result.stdout.contains("Runs as: you (the running Caddy)"))
    #expect(result.stdout.contains("Caddy storage: \(machine.storage) (the Caddyfile's storage line)"))
    #expect(result.stdout.contains("devsite node log: \(machine.home)/Library/Logs/devsite/node.log"))
    #expect(result.stdout
        .contains("Tailscale secret: login Keychain, service devsite, account tailscale-oauth-client-secret\n"))
    #expect(result.stdout.contains(
        "Caddyfile backups: \(machine.caddyfile).pre-devsite (not written), \(machine.caddyfile).bak (not written)",
    ))
    #expect(result.stdout.contains(
        "devsite's settings: \(machine.home)/Library/Application Support/devsite/config.json",
    ))
    #expect(result.stdout.contains("\(tick) the devsite node answers on 127.0.0.1:47380"))
    #expect(result.stdout.contains("\(tick) the devsite node runs devsite 0.0.0 or newer"))
    #expect(result.stdout.contains("\(tick) the devsite node runs from devsite.app, signed by devsite"))
    #expect(result.stdout.contains("\(tick) no project runs a devsite newer than the devsite node"))
    #expect(result.stdout.contains("\(tick) Caddy is installed — Homebrew at \(machine.prefix)"))
    #expect(result.stdout.contains("\(tick) Caddy's admin API answers"))
    #expect(result.stdout.contains("\(tick) Caddy has devsite's route for *.internal and *.localhost"))
    #expect(result.stdout.contains("\(tick) devsite's route starts with the LAN guard"))
    #expect(result.stdout.contains("\(tick) no route before devsite's takes its names"))
    #expect(result.stdout.contains("\(tick) the served certificate chains to the CA in Caddy's storage"))
    #expect(result.stdout.contains("\(tick) that CA is trusted in the keychain"))
    #expect(result.stdout.contains("\(tick) every devSite name of this repo is valid and used by one project only"))
    #expect(result.stdout.contains("\(tick) web is used by this repo only"))
    #expect(result.stdout.contains("Every check is green."))
    #expect(!result.stdout.contains("✗"))
    #expect(result.status == 0)
    #expect(machine.snapshot() == before)
    #expect(result.programs == ["ps", "brew", "codesign", "security", "openssl", "security"])
    // The Setup section's Tailscale secret line reads the item's attributes, never the secret.
    #expect(result.calls.contains("security find-generic-password -s devsite -a tailscale-oauth-client-secret"))
    // The certificate check connects to this machine with the host as SNI, so it needs no DNS.
    #expect(result.calls.contains("openssl s_client -connect 127.0.0.1:443 -servername \(host) -showcerts"))
    #expect(result.calls.last == "security verify-cert -c \(machine.storage)/pki/authorities/local/root.crt -p ssl")
}

@Test func `a Caddyfile with no storage line and Caddy stopped: Setup names the data dir brew services gives Caddy`(
) throws {
    let machine = Machine(caddyfile: "import devsite.d/*.caddy # devsite\n")
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains(
        "Caddy storage: \(machine.prefix)/var/lib/caddy (the data dir `brew services` gives Caddy)",
    ))
}

@Test func `the Setup section names every place devsite writes, written or not, and never turns a check red`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let root = "\(machine.systemRoot)/Library/Application Support/devsite"
    let daemon = "\(machine.systemRoot)/Library/LaunchDaemons/ai.den.devsite.dnsmasq.plist"
    machine.fake("security", "[ \"$1\" = find-generic-password ] && exit 44\nexit 0")
    let none = machine.run()
    #expect(none.stdout.contains("devsite.app: \(machine.systemRoot)/Applications/devsite.app\n"))
    #expect(none.stdout.contains(
        "devsite's root files: \(root)/dnsmasq.conf (not written), \(root)/dnsmasq-watcher.zsh (not written), "
            + "\(machine.caddyFirewallWatcher), \(root)/setup-firewall-added (not written), "
            + "\(root)/dnsmasq-firewall-added (not written), \(root)/caddy-firewall-added (not written)\n",
    ))
    #expect(none.stdout.contains("devsite's dnsmasq LaunchDaemon: \(daemon) (not written)"))
    #expect(none.stdout.contains("devsite's Caddy firewall LaunchDaemon: \(machine.caddyFirewallPlist)\n"))
    #expect(none.stdout.contains(
        "Tailscale secret: login Keychain, service devsite, account tailscale-oauth-client-secret (not stored)",
    ))
    #expect(none.stdout.contains("Every check is green."))
    #expect(none.status == 0)

    for file in [
        daemon,
        "\(root)/dnsmasq.conf",
        "\(root)/dnsmasq-watcher.zsh",
        "\(root)/dnsmasq-firewall-added",
        "\(root)/caddy-firewall-added",
        "\(root)/setup-firewall-added",
        "\(machine.caddyfile).pre-devsite",
        "\(machine.caddyfile).bak",
    ] {
        write("", to: file)
    }
    let all = machine.run()
    #expect(all.stdout.contains(
        "devsite's root files: \(root)/dnsmasq.conf, \(root)/dnsmasq-watcher.zsh, \(machine.caddyFirewallWatcher), "
            + "\(root)/setup-firewall-added, \(root)/dnsmasq-firewall-added, \(root)/caddy-firewall-added\n",
    ))
    #expect(all.stdout.contains("devsite's dnsmasq LaunchDaemon: \(daemon)\n"))
    #expect(all.stdout.contains("Caddyfile backups: \(machine.caddyfile).pre-devsite, \(machine.caddyfile).bak\n"))
    #expect(all.stdout.contains("Every check is green."))
    #expect(all.status == 0)
}

// MARK: - The Caddy checks, red

@Test func `the admin API does not answer: red with its fix, and the route and served-certificate checks are skipped`(
) throws {
    let machine = Machine()
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains("✗ Caddy's admin API answers — no answer"))
    #expect(result.stdout.contains("fix: run `bunx devsite init`"))
    #expect(result.stdout.contains("– devsite's route — it needs the admin API"))
    #expect(result.stdout.contains(
        "– the served certificate chains to the CA in Caddy's storage — Caddy's admin API does not answer",
    ))
    #expect(result.stdout.contains("1 check red."))
    #expect(result.status == 1)
}

@Test func `no route names *.internal: red`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ Caddy has devsite's route for *.internal and *.localhost — no route names *.internal and *.localhost",
    ))
    #expect(result.status == 1)
}

@Test func `a route without the LAN guard: red`() throws {
    let machine = Machine()
    let unguarded: [String: Any] = [
        "match": [["host": ["*.internal", "*.localhost"]]],
        "handle": [["handler": "reverse_proxy", "upstreams": [["dial": "127.0.0.1:47380"]]]],
        "terminal": true,
    ]
    try machine.caddyRuns(routes: [unguarded])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ devsite's route starts with the LAN guard — the guard is missing, so the LAN reaches the dev servers",
    ))
    #expect(result.status == 1)
}

@Test func `a route before devsite's that takes every .localhost name: red, naming that route`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [["match": [["host": ["*.localhost"]]], "handle": [], "terminal": true], nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ no route before devsite's takes its names — route 0 of server srv0 (*.localhost) comes first",
    ))
    #expect(result.stdout.contains("fix: delete that route from Caddy's config"))
    #expect(result.status == 1)
}

@Test func `routes before devsite's for names of the user's own: green`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [
        ["match": [["host": ["muxa.internal", "*.api.internal"]]], "handle": [], "terminal": true], nodeRoute(),
    ])
    try machine.nodeAnswers()
    let result = machine.run()
    // `*.api.internal` stands for two labels, so it takes no devsite name.
    #expect(result.stdout.contains("\(tick) no route before devsite's takes its names"))
    #expect(result.status == 0)
}

@Test func `a route with no host matcher before the devsite host matches every host: red`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [["handle": [], "terminal": true], nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains("route 0 of server srv0 (every host) comes first"))
    #expect(result.status == 1)
}

@Test func `a wildcard in the first label matches, as Caddy's host matcher does: red`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [["match": [["host": ["*.internal"]]], "handle": [], "terminal": true], nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains("route 0 of server srv0 (*.internal) comes first"))
    #expect(result.status == 1)
}

@Test func `a guard that allows fewer sources still keeps the LAN out: green`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute(allowing: ["127.0.0.1"])])
    try machine.nodeAnswers()
    #expect(machine.run().stdout.contains("\(tick) devsite's route starts with the LAN guard"))
}

@Test func `a guard that lets the LAN in: red`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute(allowing: ["127.0.0.1", "192.168.0.0/16"])])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains(
        """
        ✗ devsite's route starts with the LAN guard — the guard lets 192.168.0.0/16 in, so the LAN reaches the dev \
        servers
        """,
    ))
    #expect(result.status == 1)
}

@Test func `the served certificate comes from another CA: red`() throws {
    let machine = Machine(root: Pki.shared.otherRoot)
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains(
        """
        ✗ the served certificate chains to the CA in Caddy's storage — \(host) is served a certificate from another CA
        """,
    ))
    #expect(result.status == 1)
}

@Test func `no certificate is served: red`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.fake("openssl", "exit 0")
    let result = machine.run()
    #expect(result.stdout.contains("no certificate served for \(host) on 127.0.0.1:443"))
    #expect(result.status == 1)
}

@Test func `no CA in Caddy's storage: red, and the trust check is skipped`() throws {
    let machine = Machine(root: nil)
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains("✗ the served certificate chains to the CA in Caddy's storage — no CA at"))
    #expect(result.stdout.contains("– that CA is trusted in the keychain — no CA to check"))
    #expect(result.programs == ["ps", "brew", "codesign", "security"])
    #expect(result.status == 1)
}

@Test func `the CA is not trusted in the keychain: red`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.fake("security", """
    [ "$1" = verify-cert ] && exit 1
    echo '    "icmt"<blob>="Only devsite.app reads this secret with no prompt."'
    """)
    let result = machine.run()
    #expect(result.stdout.contains("✗ that CA is trusted in the keychain"))
    #expect(result.status == 1)
}

@Test func `a one-line storage file_system <path>: the CA checks read that storage`() throws {
    let machine = Machine()
    write("{\n\tstorage file_system \(machine.storage)\n}\n", to: machine.caddyfile)
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains("Caddy storage: \(machine.storage) (the Caddyfile's storage line)"))
    #expect(result.stdout.contains("\(tick) the served certificate chains to the CA in Caddy's storage"))
    #expect(result.status == 0)
}

@Test func `a storage kind other than file_system: the CA checks read the CA from GET /pki/ca/local`() throws {
    let machine = Machine()
    write("{\n\tstorage redis {\n\t\thost 127.0.0.1\n\t}\n}\n", to: machine.caddyfile)
    let caAnswer = (200, json(["root_certificate": Pki.shared.root]))
    try machine.caddyRuns(routes: [nodeRoute()], extra: ["/pki/ca/local": caAnswer])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains("Caddy storage: not read by devsite (the Caddyfile's storage line, storage redis)"))
    #expect(result.stdout.contains("\(tick) the served certificate chains to the CA in Caddy's storage"))
    #expect(result.stdout.contains("\(tick) that CA is trusted in the keychain — the CA Caddy's admin API gives"))
    #expect(result.status == 0)
}

@Test func `a storage devsite cannot read and no CA from the admin API: the CA checks are skipped, not red`() throws {
    let machine = Machine()
    write("{\n\tstorage redis {\n\t\thost 127.0.0.1\n\t}\n}\n", to: machine.caddyfile)
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains(
        """
        – the served certificate chains to the CA in Caddy's storage — devsite cannot read the Caddyfile's storage \
        line, storage redis, and Caddy's admin API gives no CA
        """,
    ))
    #expect(result.programs == ["ps", "brew", "codesign", "security"])
    #expect(result.status == 0)
}

// MARK: - The checks of this repo

@Test func `a project in another repo uses the same name: red, naming its folder`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(projects: ["web": ["folder": "/Users/me/Projects/shop"]])
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ web is used by this repo only — the project in /Users/me/Projects/shop uses it too",
    ))
    #expect(result.stdout.contains("fix: pick another devSite.name for web"))
    #expect(result.status == 1)
}

@Test func `a devSite name that is not one DNS label: red`() throws {
    let machine = Machine()
    write(json(["name": "web", "devSite": ["name": "web.test"]]), to: "\(machine.repo)/apps/web/package.json")
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains("✗ every devSite name of this repo is valid and used by one project only"))
    #expect(result.stdout.contains("is not one DNS label"))
    #expect(result.status == 1)
}

@Test func `two projects of this repo declare one name: red`() throws {
    let machine = Machine()
    write(json(["name": "api", "devSite": ["name": "Web"]]), to: "\(machine.repo)/apps/api/package.json")
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains("devSite.name \"web\" is declared by both"))
    #expect(result.status == 1)
}

@Test func `outside a repo: the machine checks run and the repo checks are skipped`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run(cwd: machine.home)
    #expect(result.stdout.contains("\(tick) Caddy's admin API answers"))
    #expect(result.stdout.contains("Skipped the checks of this repo: no package.json#devSite in \(machine.home)."))
    #expect(result.status == 0)
}

@Test func `doctor as root refuses, with init's reason`() {
    let machine = Machine()
    machine.env["DEVSITE_UID"] = "0"
    let result = machine.run()
    #expect(result.status == 1)
    #expect(result.stderr.contains("devsite doctor is running as root."))
    #expect(result.stderr.contains("bunx devsite doctor"))
    #expect(result.calls.isEmpty)
}

// MARK: - The settings

@Test func `a settings file devsite cannot use stops doctor, naming the setting`() {
    let machine = Machine()
    machine.settings(["caddy": ["user": "admin"]])
    let bad = machine.run()
    #expect(bad.stderr
        .contains("caddy.user must be \"user\" or \"root\", not \"admin\"; delete the key to use the default"))
    #expect(bad.status == 1)
    machine.settings(["dnsmasq": ["run": "auto"]])
    #expect(machine.run().stderr.contains(
        "dnsmasq.run must be \"manual\", not \"auto\"; delete the key to use the default",
    ))
    machine.settings(["caddy": ["reloads": "manual"]])
    #expect(machine.run().stderr.contains("unknown setting caddy.reloads"))
    machine.settings(["caddy": ["reload": "manual"]])
    #expect(machine.run().stderr
        .contains("unknown setting caddy.reload (known: caddy.config, caddy.user, caddy.run, dnsmasq.run)"))
    machine.settings(["dns": [:]])
    let unknown = machine.run()
    #expect(unknown.stderr.contains("unknown setting dns (known: caddy.config, caddy.user, caddy.run, dnsmasq.run)"))
    #expect(unknown.status == 1)
}

@Test func `a settings file that holds no JSON object, or that devsite cannot open, stops doctor`() {
    let machine = Machine()
    let file = "\(machine.home)/Library/Application Support/devsite/config.json"
    for text in [#"["caddy"]"#, #""caddy""#, "[]", "1", "true", "null"] {
        write(text, to: file)
        let result = machine.run()
        #expect(result.stderr == "\(file) must hold a JSON object, not \(text)\n")
        #expect(result.status == 1)
    }
    write("{caddy", to: file)
    let invalid = machine.run()
    #expect(invalid.stderr.hasPrefix("\(file) is not valid JSON: "))
    #expect(!invalid.stderr.contains("correct format"))
    #expect(invalid.status == 1)
    write("{}", to: file)
    chmod(file, 0)
    #expect(machine.run().stderr == "\(file) cannot be read\n")
}
