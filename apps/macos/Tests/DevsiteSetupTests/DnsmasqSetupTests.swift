@testable import DevsiteDaemons

// `devsite setup`'s dnsmasq steps (ADR 0003): devsite's dnsmasq on the Tailscale IP, per Tailscale and dnsmasq scenario. Each test reads what the setup printed, which programs it ran, and its exit code; the stand-in sudo runs its script.
import DevsiteMachine
@testable import DevsiteSetup
import DevsiteSteps
import Foundation
import Testing

private let label = "ai.den.devsite.dnsmasq"

/// A set-up Caddy and node, Tailscale as `net` gives it, devsite.app's stored secret, and a sudo that runs its script.
private func dnsmasqMachine(_ net: DnsNet, setUp: (Machine) -> Void = { _ in }) throws -> Machine {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.brewInstalls()
    machine.tailnet(net)
    machine.keychain(StandInKeychain(secret: true))
    machine.sudoRunsScript()
    // macOS ships the directory; the setup writes into it.
    try FileManager.default.createDirectory(
        atPath: (machine.dnsmasqPlist as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
    )
    machine.env["DEVSITE_DNSMASQ_WAIT_MS"] = "0"
    setUp(machine)
    return machine
}

private func dnsmasqSnapshot(_ machine: Machine) -> [String: String] {
    var out: [String: String] = [:]
    for path in [machine.dnsmasqConf, machine.dnsmasqWatcher, machine.dnsmasqPlist] {
        out[path] = readText(path)
    }
    return out
}

@Test func `no Tailscale: the setup runs no dnsmasq step`() throws {
    let machine = try dnsmasqMachine(DnsNet()) { $0.fake("tailscale", "exit 127") }
    try FileManager.default.removeItem(atPath: "\(machine.bin)/tailscale")
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("Nothing to do: the setup changed nothing."))
    #expect(!result.calls.contains { $0.hasPrefix("brew install") || $0.hasPrefix("launchctl") })
    #expect(machine.sudoScripts(result).isEmpty)
    #expect(result.status == 0)
}

@Test func `a Tailscale that gives no IP: the setup runs no dnsmasq step`() throws {
    let machine = try dnsmasqMachine(DnsNet()) { $0.fake("tailscale", "exit 1") }
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("The setup changed nothing: no step fixes the red check above."))
    #expect(machine.sudoScripts(result).isEmpty)
}

@Test func `a fresh install: dnsmasq installed, devsite's files written and loaded in one sudo call`() throws {
    let machine = try dnsmasqMachine(DnsNet(dig: nil, digAfter: tailscaleIp, resolver: nil, loaded: false))
    let dry = machine.run(["setup", "--dry-run"])
    #expect(dry.stdout.contains("+listen-address=\(tailscaleIp)"))
    #expect(dry.stdout.contains("+address=/internal/\(tailscaleIp)"))
    #expect(dry.stdout.contains("+\t\t<string>\(machine.dnsmasqBinary)</string>"))
    #expect(dry.stdout.contains("+\t\t<string>\(machine.dnsmasqWatcher)</string>"))
    #expect(dry.stdout.contains("+  scutil <&0 & s=$!"))
    #expect(dry.stdout.contains("+\t\t<key>SuccessfulExit</key>\n+\t\t<false/>"))
    machine.tailnet(DnsNet(dig: nil, digAfter: tailscaleIp, resolver: tailscaleIp, loaded: false))
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("\(machine.dnsmasqConf) — devsite's dnsmasq config, new"))
    #expect(result.stdout.contains("\(machine.dnsmasqWatcher) — devsite's dnsmasq watcher, new"))
    #expect(result.stdout.contains("\(machine.dnsmasqPlist) — devsite's dnsmasq LaunchDaemon, new"))
    #expect(!result.stdout.contains("relative paths are in"))
    #expect(result.stdout.contains("Step 1 of 2: install dnsmasq with Homebrew"))
    #expect(result.stdout.contains("Step 2 of 2: run devsite's dnsmasq on \(tailscaleIp)  [sudo]"))
    #expect(result.stdout.contains("""
    devsite's LaunchDaemon \(machine.dnsmasqPlist) runs dnsmasq as root with \(machine.dnsmasqConf) while this \
    machine has a Tailscale IP: it listens on \(tailscaleIp) only and answers .internal with \(tailscaleIp)
    """))
    #expect(result.stdout.contains("before each start, it lets dnsmasq through the macOS firewall"))
    #expect(result.calls.contains("brew install dnsmasq"))
    let scripts = machine.sudoScripts(result)
    try #require(scripts.count == 1)
    let dir = (machine.dnsmasqConf as NSString).deletingLastPathComponent
    #expect(scripts[0].contains("install -d -m 755 '\(dir)'"))
    #expect(scripts[0].contains(" \(shellQuote(machine.dnsmasqPlist)) && launchctl bootstrap system "))
    #expect(!scripts[0].contains("bootout") && !scripts[0].contains("kickstart"))
    #expect(readText(machine.dnsmasqConf) == renderDnsmasqConf(tailscaleIp))
    #expect(readText(machine.dnsmasqWatcher) == renderDnsmasqWatcher())
    #expect(result.stdout.contains("✓ dnsmasq on the Tailscale IP (\(tailscaleIp)) answers .internal with it"))
    #expect(result.stdout.contains("✓ this machine resolves .internal to \(tailscaleIp)"))
    #expect(result.status == 0)
}

@Test func `a LaunchDaemon that names another dnsmasq: unloaded, dropped by launchd, and loaded again`() throws {
    let machine = try dnsmasqMachine(DnsNet(dig: nil, digAfter: tailscaleIp)) {
        $0.dnsmasqInstalled()
        $0.dnsmasqFiles(tailscaleIp, binary: "/usr/local/opt/dnsmasq/sbin/dnsmasq", watcher: true)
    }
    let dry = machine.run(["setup", "--dry-run"])
    #expect(dry.stdout.contains("-\t\t<string>/usr/local/opt/dnsmasq/sbin/dnsmasq</string>"))
    #expect(dry.stdout.contains("+\t\t<string>\(machine.dnsmasqBinary)</string>"))
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("\(machine.dnsmasqPlist) — devsite's dnsmasq LaunchDaemon, rewritten"))
    let script = try #require(machine.sudoScripts(result).first)
    #expect(!script.contains("dnsmasq.conf'"))
    #expect(script.contains(
        "launchctl bootout system/\(label) && sh -c 'i=0; while launchctl print system/\(label) >/dev/null 2>&1;",
    ))
    #expect(script.contains("done' && launchctl bootstrap system "))
    #expect(result.status == 0)
}

@Test func `a set-up machine: no question and no sudo`() throws {
    let machine = try dnsmasqMachine(DnsNet()) {
        $0.dnsmasqInstalled()
        $0.dnsmasqFiles(tailscaleIp)
    }
    let before = dnsmasqSnapshot(machine)
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("Nothing to do: the setup changed nothing."))
    #expect(!result.stdout.contains(applyPrompt))
    #expect(machine.sudoScripts(result).isEmpty)
    #expect(dnsmasqSnapshot(machine) == before)
    #expect(result.status == 0)
}

@Test func `a changed Tailscale IP: the config rewritten and dnsmasq restarted`() throws {
    let machine = try dnsmasqMachine(DnsNet(dig: nil, digAfter: tailscaleIp, resolver: nil)) {
        $0.dnsmasqInstalled()
        $0.dnsmasqFiles(oldTailscaleIp)
    }
    let dry = machine.run(["setup", "--dry-run"])
    #expect(dry.stdout.contains("-listen-address=\(oldTailscaleIp)"))
    #expect(dry.stdout.contains("+listen-address=\(tailscaleIp)"))
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 1: run devsite's dnsmasq on \(tailscaleIp)  [sudo]"))
    #expect(result.stdout.contains(
        "the Tailscale IP changed from \(oldTailscaleIp); dnsmasq rereads it only on a restart, so sudo runs again",
    ))
    #expect(result.stdout.contains("\(machine.dnsmasqConf) — devsite's dnsmasq config, rewritten"))
    #expect(!result.calls.contains("brew install dnsmasq"))
    let script = try #require(machine.sudoScripts(result).first)
    #expect(script
        .hasSuffix("dnsmasq.conf' && launchctl kickstart -k system/\(label); } || failed=1; exit ${failed:-0}"))
    // The LaunchDaemon did not change, so it stays loaded.
    #expect(!script.contains(".plist"))
    #expect(result.status == 0)
}

@Test func `devsite's files are current but dnsmasq gives no answer: a restart, with no write`() throws {
    let machine = try dnsmasqMachine(DnsNet(dig: nil, digAfter: tailscaleIp)) {
        $0.dnsmasqInstalled()
        $0.dnsmasqFiles(tailscaleIp)
    }
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 1: restart devsite's dnsmasq on \(tailscaleIp)  [sudo]"))
    #expect(machine.sudoScripts(result) == [
        "{ launchctl kickstart -k system/\(label); } || failed=1; exit ${failed:-0}",
    ])
    #expect(result.status == 0)
}

@Test func `the watcher file is missing: it is written and the loaded LaunchDaemon restarted`() throws {
    let machine = try dnsmasqMachine(DnsNet(dig: nil, digAfter: tailscaleIp)) {
        $0.dnsmasqInstalled()
        $0.dnsmasqFiles(tailscaleIp, binary: $0.dnsmasqBinary, watcher: false)
    }
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 1: run devsite's dnsmasq on \(tailscaleIp)  [sudo]"))
    let script = try #require(machine.sudoScripts(result).first)
    #expect(script.contains("dnsmasq-watcher.zsh' && launchctl kickstart -k system/\(label)"))
    #expect(!script.contains("dnsmasq.conf'"))
    #expect(result.status == 0)
}

@Test(arguments: [tailscaleIp, "127.0.0.1", "NXDOMAIN"])
func `a dnsmasq of the user's own on the Tailscale IP: the setup adds none and leaves it`(answer: String) throws {
    let machine = try dnsmasqMachine(DnsNet(
        dig: answer,
        resolver: answer == "NXDOMAIN" ? nil : answer,
        loaded: false,
    )) {
        $0.dnsmasqInstalled()
    }
    let result = machine.run(["setup"])
    // An answer that is not the Tailscale IP leaves its own check and the resolver check red.
    #expect(result.stdout.contains(answer == tailscaleIp
            ? "Nothing to do: the setup changed nothing."
            : "The setup changed nothing: no step fixes the 2 red checks above. Follow the fix shown under each."))
    #expect(machine.sudoScripts(result).isEmpty)
    #expect(dnsmasqSnapshot(machine).values.allSatisfy { $0 == nil })
}

@Test func `dnsmasq.run manual: the setup installs and runs no dnsmasq`() throws {
    let machine = try dnsmasqMachine(DnsNet(dig: nil, resolver: nil, loaded: false)) {
        $0.settings(["dnsmasq": ["run": "manual"]])
    }
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("The setup changed nothing: no step fixes the red check above."))
    #expect(!result.calls.contains { $0.hasPrefix("brew install") })
    #expect(machine.sudoScripts(result).isEmpty)
    #expect(result.status == 0)
}

@Test func `a Tailscale that is switched off but still reports its IP: no sudo`() throws {
    let machine = try dnsmasqMachine(DnsNet(backend: "Stopped", dig: nil, resolver: nil)) {
        $0.dnsmasqInstalled()
        $0.dnsmasqFiles(tailscaleIp)
    }
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("The setup changed nothing: no step fixes the red check above."))
    #expect(machine.sudoScripts(result).isEmpty)
}
