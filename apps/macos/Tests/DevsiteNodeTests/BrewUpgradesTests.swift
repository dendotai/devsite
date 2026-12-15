// The node's repair after a `brew upgrade` (#250, ADR 0009): stand-ins for ps, brew, the macOS firewall's CLI, and notifyutil log each call in order, over a scratch Homebrew prefix whose kegs the test makes.
@testable import DevsiteNode
import Foundation
import Testing

/// Before any keg a test pours, and after.
private let longAgo = "Mon Jan  6 10:00:00 2020"
private let later = "Fri Jan  1 10:00:00 2100"

private final class Brew {
    let dir: String
    let prefix: String
    let log: String
    let env: [String: String]

    /// caddyStarted, dnsmasqStarted: the start `ps` shows for each process, nil for none; servicePid: the pid `brew services` runs Caddy as; allowed: the firewall allows the new Caddy before any notification; firewallOn: its state.
    init(caddyStarted: String?, dnsmasqStarted: String? = nil, servicePid: Int = 701, allowed: Bool = true,
         firewallOn: Bool = true) throws
    {
        dir = (realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) } ?? NSTemporaryDirectory())
            + "/devsite-brew-\(UUID().uuidString)"
        prefix = "\(dir)/prefix"
        log = "\(dir)/calls"
        let root = "\(dir)/system"
        let bin = "\(dir)/bin"
        let support = "\(dir)/home/Library/Application Support/devsite"
        env = [
            "PATH": "\(bin):/usr/bin:/bin", "DEVSITE_SYSTEM_ROOT": root, "DEVSITE_BREW_PREFIX": prefix,
            "DEVSITE_USER_HOME": "\(dir)/home", "DEVSITE_FIREWALL_WAIT_MS": "2000",
        ]
        try FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
        for formula in ["caddy", "dnsmasq"] {
            try keg(formula, "2.0")
        }
        let user = NSUserName()
        var listed = ""
        if let caddyStarted {
            listed += "701 \(user) \(caddyStarted) \(prefix)/opt/caddy/bin/caddy run --config \(prefix)/etc/Caddyfile\n"
        }
        if let dnsmasqStarted {
            let conf = "\(root)/Library/Application Support/devsite/dnsmasq.conf"
            listed += "702 root \(dnsmasqStarted) \(prefix)/opt/dnsmasq/sbin/dnsmasq --keep-in-foreground "
                + "--conf-file=\(conf)\n"
        }
        let posted = "\(dir)/posted"
        let caddy = "\(prefix)/Cellar/caddy/2.0/bin/caddy"
        let entry = "1 : \(caddy) \\n\\t(Allow incoming connections)\\n"
        script("\(bin)/ps", "cat <<'PS_END'\n\(listed)PS_END")
        script("\(bin)/brew", """
        [ "$1 $2" = "services info" ] && printf '[{"name":"caddy","pid":\(servicePid)}]'
        true
        """)
        script("\(root)/usr/libexec/ApplicationFirewall/socketfilterfw", """
        case "$1" in
        --getglobalstate) echo 'Firewall is \(firewallOn ? "enabled" : "disabled"). (State = 1)' ;;
        --listapps) [ -n '\(allowed ? "1" : "")' ] || [ -e '\(posted)' ] && printf '\(entry)' ;;
        esac
        true
        """)
        script("\(root)/usr/bin/notifyutil", "/usr/bin/touch '\(posted)'")
    }

    deinit {
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// A keg poured now, linked from opt as `brew upgrade` links it. A pour keeps the bottle's creation and modification times, so the files carry a date before every start the tests use.
    func keg(_ formula: String, _ version: String) throws {
        let keg = "\(prefix)/Cellar/\(formula)/\(version)"
        let binDir = formula == "dnsmasq" ? "sbin" : "bin"
        try FileManager.default.createDirectory(atPath: "\(keg)/\(binDir)", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(keg)/\(binDir)/\(formula)", contents: Data())
        let built = Date(timeIntervalSince1970: 1_500_000_000)
        for path in [keg, "\(keg)/\(binDir)/\(formula)"] {
            try FileManager.default.setAttributes([.creationDate: built, .modificationDate: built], ofItemAtPath: path)
        }
        try FileManager.default.createDirectory(atPath: "\(prefix)/opt", withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: "\(prefix)/opt/\(formula)")
        try FileManager.default.createSymbolicLink(atPath: "\(prefix)/opt/\(formula)", withDestinationPath: keg)
    }

    private func script(_ path: String, _ body: String) {
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
        )
        let name = (path as NSString).lastPathComponent
        FileManager.default.createFile(
            atPath: path, contents: Data("#!/bin/sh\nprintf '%s\\n' \"\(name) $*\" >> '\(log)'\n\(body)\n".utf8),
        )
        chmod(path, 0o755)
    }

    func settings(_ text: String) {
        FileManager.default.createFile(
            atPath: "\(dir)/home/Library/Application Support/devsite/config.json", contents: Data(text.utf8),
        )
    }

    /// The calls that change something: posts and the restart.
    var actions: [String] {
        calls.filter { $0.hasPrefix("notifyutil") || $0.hasPrefix("brew services restart") }
    }

    var calls: [String] {
        ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func repair() {
        BrewUpgrades(env: env, prefix: prefix).repair()
    }
}

@Test func `a Caddy that started before the upgrade restarts through brew services`() throws {
    let brew = try Brew(caddyStarted: longAgo)
    brew.repair()
    #expect(brew.actions == ["brew services restart caddy"])
}

@Test func `a new Caddy the firewall does not allow: the node notifies the watcher, waits for the entry, then restarts`(
) throws {
    let brew = try Brew(caddyStarted: longAgo, allowed: false)
    brew.repair()
    #expect(brew.actions == ["notifyutil -p ai.den.devsite.caddy-firewall", "brew services restart caddy"])
}

@Test func `a Caddy that started after its keg was made is left running`() throws {
    let brew = try Brew(caddyStarted: later)
    brew.repair()
    #expect(brew.actions.isEmpty)
}

@Test func `caddy.run manual: the node neither notifies nor restarts`() throws {
    let brew = try Brew(caddyStarted: longAgo, allowed: false)
    brew.settings(#"{"caddy":{"run":"manual"}}"#)
    brew.repair()
    #expect(brew.actions.isEmpty)
}

@Test(arguments: [#"{"caddy":{"rum":"manual"}}"#, "[]", "null", "{"])
func `a settings file devsite cannot use: the node neither notifies nor restarts`(_ text: String) throws {
    let brew = try Brew(caddyStarted: longAgo, allowed: false)
    brew.settings(text)
    brew.repair()
    #expect(brew.actions.isEmpty)
}

@Test func `a settings file devsite cannot open: the node neither notifies nor restarts`() throws {
    let brew = try Brew(caddyStarted: longAgo, allowed: false)
    brew.settings("{}")
    chmod("\(brew.dir)/home/Library/Application Support/devsite/config.json", 0)
    brew.repair()
    #expect(brew.actions.isEmpty)
}

@Test func `a Caddy that brew services does not run is the user's to restart`() throws {
    let brew = try Brew(caddyStarted: longAgo, servicePid: 999)
    brew.repair()
    #expect(brew.actions.isEmpty)
}

@Test func `with the firewall off the node posts nothing for Caddy`() throws {
    let brew = try Brew(caddyStarted: later, allowed: false, firewallOn: false)
    brew.repair()
    #expect(brew.actions.isEmpty)
}

@Test func `devsite's dnsmasq that started before the upgrade: the node notifies the dnsmasq watcher`() throws {
    let brew = try Brew(caddyStarted: nil, dnsmasqStarted: longAgo)
    brew.repair()
    #expect(brew.actions == ["notifyutil -p ai.den.devsite.dnsmasq"])
}

@Test func `devsite's dnsmasq that started after its keg: no notification`() throws {
    let brew = try Brew(caddyStarted: nil, dnsmasqStarted: later)
    brew.repair()
    #expect(brew.actions.isEmpty)
}

/// Each wait has its own limit, as a machine busy with the other tests runs each new stand-in slowly the first time macOS checks it. The relink waits until the first repair ended, its last call the firewall's state.
@Test func `an upgrade that relinks opt makes the watch run the repair again`() async throws {
    let brew = try Brew(caddyStarted: later, firewallOn: false)
    var env = brew.env
    env["DEVSITE_BREW_SETTLE_MS"] = "100"
    watchBrewUpgrades(env: env)
    let looks = { brew.calls.count(where: { $0.hasPrefix("ps ") }) }
    let repaired = { brew.calls.count(where: { $0.hasPrefix("socketfilterfw --getglobalstate") }) }
    try await waitUntil { repaired() >= 1 }
    #expect(looks() == 1)
    try brew.keg("caddy", "2.1")
    try await waitUntil { repaired() >= 2 }
    #expect(looks() == 2)
}

private func waitUntil(_ done: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(30)
    while !done(), Date() < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Test func `ps lines parse into pid, user, start, and args`() {
    let processes = parseProcesses("  701 me Mon Jan  6 10:00:00 2020 /opt/homebrew/opt/caddy/bin/caddy run\n")
    #expect(processes.count == 1)
    #expect(processes.first?.pid == 701)
    #expect(processes.first?.user == "me")
    #expect(processes.first?.program == "/opt/homebrew/opt/caddy/bin/caddy")
    #expect(processes.first?.args == "/opt/homebrew/opt/caddy/bin/caddy run")
}
