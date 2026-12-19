// `devsite setup`'s Caddyfile steps: the edit and its backups, devsite.d, the storage pin, default_bind, and the routes a load drops. The built program run over a scratch machine (Tests/DevsiteSetupTests/Machine.swift).
@testable import DevsiteCaddy
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

// MARK: - The Caddyfile machine

@Test func `a changed route file with Caddy running: the setup writes it and loads the config, with no sudo`() throws {
    let machine = try caddyMachine()
    machine.staleRoute()
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 2: write 1 file in \(machine.prefix)/etc, as the diff below shows"))
    #expect(result.stdout.contains("devsite.d/node.caddy — devsite's route to the devsite node, rewritten"))
    #expect(result.stdout.contains("Step 2 of 2: load the Caddy config through Caddy's admin API"))
    #expect(result.calls.contains("caddy reload --config \(machine.caddyfile) --adapter caddyfile"))
    #expect(!result.programs.contains("sudo"))
    #expect(!result.calls.contains { $0.hasPrefix("brew") && !$0.hasPrefix("brew services info") })
    #expect(readText("\(machine.devsiteDir)/node.caddy")?.hasPrefix("# devsite: the route") == true)
    #expect(result.stdout.contains("From now on, run `bun dev` in any project; it needs no sudo."))
    #expect(result.status == 0)
}

@Test func `the write step points at the diff in the plan only, not while it runs`() throws {
    let machine = try caddyMachine()
    machine.staleRoute()
    let result = machine.run(["setup"], typing: "y")
    let parts = result.stdout.components(separatedBy: "Apply these changes")
    #expect(parts.first?.contains(", as the diff below shows") == true)
    #expect(parts.last?.contains("write 1 file in ") == true)
    #expect(parts.last?.contains("as the diff below shows") == false)
}

@Test func `the setup deletes each temp file it writes: after a dry run, a no, and a run`() throws {
    let machine = try caddyMachine()
    machine.staleRoute()
    #expect(machine.run(["setup", "--dry-run"]).stdout.contains("+++ devsite.d/node.caddy"))
    #expect(machine.tempFiles.isEmpty)
    #expect(machine.run(["setup"], typing: "n").stdout.contains("Apply these changes?"))
    #expect(machine.tempFiles.isEmpty)
    #expect(machine.run(["setup"], typing: "y").status == 0)
    #expect(machine.tempFiles.isEmpty)
}

@Test func `a failed brew install stops the setup and leaves no temp file`() throws {
    let machine = Machine(root: nil, caddyfile: "")
    try machine.nodeAnswers()
    try FileManager.default.removeItem(atPath: "\(machine.prefix)/opt")
    try FileManager.default.removeItem(atPath: machine.devsiteDir)
    machine.caddyAnswers(routes: [])
    machine.fake("brew", "exit 1")
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stderr.contains("`brew install caddy` failed"))
    #expect(machine.tempFiles.isEmpty)
    #expect(result.status == 1)
}

@Test func `a Caddyfile the setup cannot write stops it, and the message names the file`() throws {
    let machine = try caddyMachine(caddyfile: "web.localhost {\n}\n")
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: machine.caddyfile)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stderr.contains("devsite setup failed: could not write \(machine.caddyfile): "))
    #expect(readText("\(machine.caddyfile).pre-devsite") == "web.localhost {\n}\n")
    #expect(readText(machine.caddyfile) == "web.localhost {\n}\n")
    #expect(result.status == 1)
}

@Test func `counts read as plain plurals`() throws {
    let machine = try caddyMachine()
    machine.staleRoute()
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("write 1 file in "))
    #expect(result.stdout.contains("--dry-run: would change 1 file."))
    #expect(!result.stdout.contains("(s)"))
}

@Test func `a file devsite writes whole shows as one line, and in full with --dry-run`() throws {
    let machine = try caddyMachine()
    try FileManager.default.removeItem(atPath: machine.devsiteDir)
    let result = machine.run(["setup"], typing: "n")
    #expect(result.stdout.contains("devsite.d/node.caddy — devsite's route to the devsite node, new"))
    #expect(!result.stdout.contains("drops the route"))
    #expect(!result.stdout.contains("+\thandle_errors 502 503 504 {"))
    #expect(machine.run(["setup", "--dry-run"]).stdout.contains("+\thandle_errors 502 503 504 {"))
}

@Test func `a fresh machine with no Caddy: install, write, and start Caddy as you`() throws {
    let machine = Machine(root: nil, caddyfile: "")
    try machine.nodeAnswers()
    try FileManager.default.removeItem(atPath: "\(machine.prefix)/opt")
    try FileManager.default.removeItem(atPath: machine.devsiteDir)
    try? FileManager.default.removeItem(atPath: machine.caddyFirewallWatcher)
    try? FileManager.default.removeItem(atPath: machine.caddyFirewallPlist)
    try machine.adminAnswers(routes: [nodeRoute()], extra: [:], whileUp: true)
    machine.caddyAnswers(routes: [nodeRoute()])
    machine.brewInstallsAndStarts(startFails: false)
    // The trust step has the started Caddy make its CA, then trusts it, in the one sudo call.
    machine.sudoRunsScript()
    machine.fake("launchctl", "[ \"$1\" = print ] && exit 113; exit 0")
    let pem = Pki.shared.root.replacingOccurrences(of: "\n", with: "\\n")
    machine.fake("curl", "printf '%s' '{\"root_certificate\":\"\(pem)\"}'")
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("✗ Caddy is installed — Homebrew has no caddy formula at \(machine.prefix)"))
    #expect(result.stdout.contains("Step 1 of 5: install Caddy with Homebrew"))
    #expect(result.stdout.contains("Step 2 of 5: write 3 files"))
    #expect(result.stdout.contains("Step 3 of 5: start Caddy as you"))
    #expect(result.stdout.contains("Step 4 of 5: trust Caddy's local CA  [sudo]"))
    // The watcher of the Caddy this run installs joins the same sudo call, so one run leaves no check red.
    #expect(result.stdout.contains("Step 5 of 5: run devsite's Caddy firewall watcher  [sudo]"))
    #expect(afterRun(result).contains("✓ devsite's Caddy firewall watcher and LaunchDaemon are up to date"))
    #expect(result.calls.contains { $0.hasPrefix("security add-trusted-cert") })
    #expect(afterRun(result).contains("✓ Caddy is installed — Homebrew at \(machine.prefix)"))
    #expect(afterRun(result).contains("✓ Caddy's admin API answers"))
    // The start reads the config, so a certificate check that stays red names that step, not another run of the setup.
    #expect(afterRun(result).contains("fix: read the output of the step \"start Caddy as you\" above"))
    #expect(result.calls.filter { $0.hasPrefix("brew") && !$0.hasPrefix("brew services info") } == [
        "brew install caddy", "brew services start caddy",
    ])
    #expect(exists("\(machine.devsiteDir)/node.caddy"))
    #expect(result.status == 0)
}

@Test func `an installed Caddy that does not run: started with brew services start, not installed`() throws {
    let machine = Machine(caddyfile: userCaddyfile)
    try machine.nodeAnswers()
    try machine.adminAnswers(routes: [nodeRoute()], extra: [:], whileUp: true)
    machine.brewInstallsAndStarts(startFails: false)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 1: start Caddy as you"))
    #expect(result.calls.filter { $0.hasPrefix("brew") && !$0.hasPrefix("brew services info") } == [
        "brew services start caddy",
    ])
    #expect(result.status == 0)
}

@Test func `brew services start leaves Caddy down: the setup stops and names brew services restart`() throws {
    let machine = Machine(caddyfile: userCaddyfile)
    try machine.nodeAnswers()
    machine.brewInstallsAndStarts(startFails: true)
    machine.env["DEVSITE_CADDY_WAIT_MS"] = "300"
    let result = machine.run(["setup"], typing: "y")
    #expect(result.calls.contains("brew services start caddy"))
    #expect(result.stderr.contains("the Caddy service did not start within 0.3 s. See "))
    #expect(result.stderr.contains("run `brew services restart caddy`, then `bunx devsite init` again.\n"))
    #expect(result.stderr.contains("If you run Caddy another way, set caddy.run to \"manual\" in "))
    #expect(result.status == 1)
}

@Test func `--dry-run prints the numbered plan and the diff, and changes nothing`() throws {
    let machine = Machine(root: nil, caddyfile: "")
    try machine.nodeAnswers()
    try FileManager.default.removeItem(atPath: machine.devsiteDir)
    machine.caddyAnswers(routes: [])
    let before = machine.snapshot()
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("\nPlan\n  Step 1 of 3: write 3 files"))
    #expect(result.stdout.contains("Step 2 of 3: start Caddy as you"))
    #expect(result.stdout.contains("Step 3 of 3: trust Caddy's local CA  [sudo]"))
    #expect(result.stdout.contains("--dry-run: would change 3 files."))
    #expect(result.stdout.contains("+++ devsite.d/node.caddy"))
    #expect(result.stdout.contains("+\t\t\tlifetime 120h"))
    #expect(!result.programs.contains("brew") && !result.calls.contains { $0.hasPrefix("caddy reload") })
    #expect(machine.snapshot() == before)
    #expect(result.status == 0)
}

@Test func `a red check the setup cannot fix: reported with its fix, no prompt, exit 0`() throws {
    let machine = Machine(caddyfile: userCaddyfile)
    try machine.caddyRuns(routes: [["handle": [], "terminal": true], nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("✗ no route before devsite's takes its names"))
    #expect(result.stdout.contains("fix: delete that route from Caddy's config"))
    #expect(result.stdout.contains("The setup changed nothing: no step fixes the red check above."))
    #expect(result.status == 0)
}

// MARK: - The routes a load drops

@Test func `a runtime route of another tool: the load step names its hosts, in the plan and in --dry-run`() throws {
    let machine = try caddyMachine()
    try machine.caddyRuns(routes: [nodeRoute(), userSite, runtimeRoute])
    machine.caddyAnswers(routes: [nodeRoute(), userSite])
    machine.staleRoute()
    let dryRun = machine.run(["setup", "--dry-run"])
    #expect(dryRun.stdout.contains("Step 2 of 2: load the Caddy config through Caddy's admin API"))
    #expect(dryRun.stdout.contains("drops the route for api.example.internal, added at runtime by another tool"))
    #expect(dryRun.calls
        .contains { $0.wholeMatch(of: /caddy adapt --config \S+\/Caddyfile --adapter caddyfile/) != nil })
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("drops the route for api.example.internal, added at runtime by another tool"))
    #expect(result.status == 0)
}

@Test func `only devsite's own routes and the Caddyfile's: the load step lists nothing`() throws {
    let machine = try caddyMachine()
    try machine.caddyRuns(routes: [nodeRoute(), userSite])
    machine.caddyAnswers(routes: [nodeRoute(), userSite])
    machine.staleRoute()
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("Step 2 of 2: load the Caddy config through Caddy's admin API"))
    #expect(!result.stdout.contains("drops the route"))
}

@Test func `a Caddyfile that does not adapt: the load step says it cannot list the dropped routes`() throws {
    let machine = try caddyMachine()
    machine.caddyAnswers(routes: nil)
    machine.staleRoute()
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("""
    cannot list the routes this load drops: `caddy adapt` fails on the Caddyfile as the write leaves it, \
    and the load step shows Caddy's error
    """))
    #expect(result.status == 0)
}

@Test func `a runtime route with a match set that has no host matcher: named as a route for every host`() throws {
    let machine = try caddyMachine()
    let pathOnly: [String: Any] = ["match": [["host": ["site.example.com"]], ["path": ["/x"]]], "handle": []]
    try machine.caddyRuns(routes: [nodeRoute(), userSite, pathOnly])
    machine.caddyAnswers(routes: [nodeRoute(), userSite])
    machine.staleRoute()
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("drops a route that matches every host, added at runtime by another tool"))
}

@Test func `a route Caddy loaded from a site file deleted since: named as a route from a deleted file`() throws {
    let machine = try caddyMachine()
    let fromDeletedFile: [String: Any] = [
        "match": [["host": ["web.internal", "web.localhost"]]],
        "handle": [["handler": "subroute", "routes": []]], "terminal": true,
    ]
    try machine.caddyRuns(routes: [nodeRoute(), fromDeletedFile])
    machine.staleRoute()
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("""
    drops the route for web.internal, web.localhost, from a Caddyfile site block that no file holds now \
    (a file deleted since Caddy loaded it)
    """))
    #expect(!result.stdout.contains("added at runtime"))
}

@Test func `a Caddyfile that imports a file outside its directory: the adapt reads that import from its real path`(
) throws {
    let machine = try caddyMachine(caddyfile: userCaddyfile + "\nimport ../shared/*.caddy\n")
    machine.staleRoute()
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("load the Caddy config through Caddy's admin API"))
    #expect(machine.adaptedInput.contains("import \(machine.prefix)/shared/*.caddy"))
    #expect(machine.adaptedInput.contains("import devsite.d/*.caddy # devsite"))
}

// MARK: - The storage and the backups

@Test func `a storage line of the user's own: the setup writes no pin and keeps it`() throws {
    let machine =
        try caddyMachine(
            caddyfile: "{\n\tstorage file_system {\n\t\troot \"STORAGE\"\n\t}\n\temail dev@example.com\n}\n",
        )
    let result = machine.run(["setup"], typing: "y")
    #expect(machine.caddyfileText.components(separatedBy: "storage file_system").count == 2)
    #expect(machine.caddyfileText.contains("root \"\(machine.storage)\""))
    #expect(machine.caddyfileText.contains("import devsite.d/*.caddy # devsite"))
    #expect(!result.calls.contains { $0.hasPrefix("ps -E") })
    #expect(result.status == 0)
}

@Test func `no storage line and a running Caddy: the setup pins the running Caddy's data dir`() throws {
    let machine = try caddyMachine(caddyfile: "")
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.calls.contains("ps -E -ww -o command= -p 701"))
    #expect(result.stdout.contains("+\t\troot \"\(machine.prefix)/var/lib/caddy\""))
    #expect(result.status == 0)
}

@Test func `no storage line and a Caddy whose environment ps hides: no pin, and the diff shows`() throws {
    let machine = try caddyMachine(caddyfile: "")
    machine.caddyRunsAs("root")
    sudoRecords(machine)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("+import devsite.d/*.caddy # devsite"))
    #expect(!result.stdout.contains("storage file_system"))
    #expect(!result.calls.joined().contains("\(machine.caddyfile).pre-devsite"))
    #expect(!result.calls.joined().contains("\(machine.caddyfile).bak"))
    #expect(result.status == 0)
}

@Test func `the first write keeps the Caddyfile as Caddyfile.pre-devsite, and a later one as Caddyfile.bak`() throws {
    let machine = try caddyMachine(caddyfile: "# Welcome to Caddy!\n\n:80 {\n\trespond \"hi\"\n}\n")
    let first = machine.caddyfileText
    #expect(machine.run(["setup"], typing: "y").status == 0)
    #expect(readText("\(machine.caddyfile).pre-devsite") == first)
    #expect(!exists("\(machine.caddyfile).bak"))
    let second = machine.caddyfileText
    let edited = second.replacingOccurrences(of: importLine + "\n", with: "")
    write(edited, to: machine.caddyfile)
    write("", to: "\(machine.devsiteDir)/guard.caddy")
    #expect(machine.run(["setup"], typing: "y").status == 0)
    #expect(readText("\(machine.caddyfile).pre-devsite") == first)
    #expect(readText("\(machine.caddyfile).bak") == edited)
}

@Test func `a Caddyfile devsite wrote before with no Caddyfile.pre-devsite: the write keeps only Caddyfile.bak`(
) throws {
    let machine = try caddyMachine(caddyfile: "import devsite.d/*.caddy # devsite\n")
    let result = machine.run(["setup"], typing: "y")
    #expect(machine.caddyfileText.contains("on_demand_tls"))
    #expect(readText("\(machine.caddyfile).bak") == "import devsite.d/*.caddy # devsite\n")
    #expect(!exists("\(machine.caddyfile).pre-devsite"))
    #expect(result.status == 0)
}

// MARK: - default_bind

@Test func `default_bind and a user's site: the site guarded, default_bind deleted, the root way named`(
) throws {
    let machine = try caddyMachine(caddyfile: bindWithSite)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("""
    adds `import devsite-guard` to your site notes.localhost: the guard keeps the LAN out of it in place of default_bind
    """))
    #expect(result.stdout.contains("deletes \"default_bind 127.0.0.1 100.64.0.9\" from the Caddyfile"))
    #expect(result.stdout.contains("to keep default_bind instead, answer n and set caddy.user to \"root\" in"))
    #expect(machine.caddyfileText.contains("notes.localhost {\n\timport devsite-guard\n\trespond \"mine\"\n}"))
    #expect(!machine.caddyfileText.contains("default_bind"))
    #expect(result.status == 0)
}

@Test func `answering n to the guard plan: nothing changes`() throws {
    let machine = try caddyMachine(caddyfile: bindWithSite)
    let before = machine.snapshot()
    let result = machine.run(["setup"], typing: "n")
    #expect(machine.snapshot() == before)
    #expect(result.status == 1)
}

@Test func `a default_bind on a LAN address: the stop offers only caddy.user root`() {
    let machine = Machine(caddyfile: bindWithSite.replacingOccurrences(of: "100.64.0.9", with: "192.168.1.5"))
    let before = machine.snapshot()
    let result = machine.run(["setup"])
    #expect(result.stderr.contains("Your Caddyfile has a default_bind line and site blocks of your own:"))
    #expect(result.stderr.contains("  default_bind 127.0.0.1 192.168.1.5\n  notes.localhost\n"))
    #expect(!result.stderr.contains("import devsite-guard"))
    #expect(result.stderr.contains("To go on, do this, then run `bunx devsite init` again:"))
    #expect(result.stderr.contains("set caddy.user to \"root\" in"))
    #expect(result.stdout.isEmpty)
    #expect(machine.snapshot() == before)
    #expect(result.status == 1)
}

@Test func `every user's site imports devsite-guard: default_bind deleted and named in the plan`(
) throws {
    let machine = try caddyMachine(
        caddyfile: bindWithSite.replacingOccurrences(
            of: "\trespond \"mine\"",
            with: "\timport devsite-guard\n\trespond \"mine\"",
        ),
    )
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("deletes \"default_bind 127.0.0.1 100.64.0.9\" from the Caddyfile"))
    #expect(result.stdout.contains("-\tdefault_bind 127.0.0.1 100.64.0.9"))
    #expect(result.status == 0)
}

@Test func `an import of the user's own: the setup stops, because the sites it pulls in may need default_bind`() {
    let machine =
        Machine(caddyfile: "{\n\tdefault_bind 127.0.0.1\n}\n\nimport sites/*\nimport devsite.d/*.caddy # devsite\n")
    let result = machine.run(["setup"])
    #expect(result.stderr.contains("  import sites/*\n"))
    #expect(result.stderr.contains("for an import, to the site blocks of the files it pulls in"))
    #expect(result.status == 1)
}

@Test func `a root Caddy: default_bind stays and the setup goes on`() throws {
    let machine = try caddyMachine(caddyfile: bindWithSite)
    machine.settings(["caddy": ["user": "root"]])
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stderr.isEmpty)
    #expect(!result.stdout.contains("-\tdefault_bind"))
    #expect(result.status == 0)
}
