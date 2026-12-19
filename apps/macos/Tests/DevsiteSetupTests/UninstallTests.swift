// `devsite uninstall` scenarios for devsite's own files: the plan, the one y, the node's stop, the one sudo call for dnsmasq, and the secret deleted last. The built program runs over the scratch machine of Tests/DevsiteSetupTests/UninstallMachine.swift.
@testable import DevsiteSetup
import Foundation
import Testing

@Test func `uninstall's one y stops the node, removes devsite's files in one sudo call, and deletes the secret last`(
) throws {
    let devsite = try UninstallMachine()
    let result = devsite.uninstall()
    #expect(result.status == 0)
    // The route names no machine, and this machine trusts no CA.
    #expect(!result.stdout.contains(routeQuestion))
    #expect(!result.stdout.contains(trustQuestion))
    #expect(result.stdout.contains(trustCredentialsUrl))
    let plan = before(removeQuestion, in: result.stdout)
    #expect(plan.contains("Step 1 of 4: stop the devsite node, unregister it, and remove devsite.app"))
    #expect(plan.contains("Step 2 of 4: remove devsite's files in your home folder"))
    #expect(plan.contains(
        "Step 3 of 4: stop devsite's dnsmasq and remove its LaunchDaemon and root files  [sudo]",
    ))
    #expect(plan.contains("Step 4 of 4: delete the Tailscale OAuth client secret"))
    #expect(result.calls.contains("open -W -a \(devsite.appPath) --args unregister"))
    #expect(!devsite.nodeRuns)
    let fileManager = FileManager.default
    #expect(!fileManager.fileExists(atPath: devsite.appPath))
    #expect(!fileManager.fileExists(atPath: devsite.supportDir))
    #expect(!fileManager.fileExists(atPath: devsite.logDir))
    #expect(!fileManager.fileExists(atPath: devsite.launchAgentPlist))
    #expect(result.stdout.contains(ownFilesRemoved))
    #expect(devsite.sudoScripts.count == 1)
    let script = devsite.sudoScripts.first ?? ""
    let root = "\(devsite.machine.systemRoot)/Library"
    #expect(script.contains("launchctl bootout system/ai.den.devsite.dnsmasq"))
    #expect(script.contains("rm -f \(root)/LaunchDaemons/ai.den.devsite.dnsmasq.plist"))
    #expect(script.contains("rm -rf '\(root)/Application Support/devsite'"))
    let bootout = try #require(script.range(of: "bootout"))
    let removal = try #require(script.range(of: "rm -f"))
    #expect(bootout.lowerBound < removal.lowerBound)
    let calls = result.calls
    let deleted = try #require(calls.firstIndex(
        of: "security delete-generic-password -s devsite -a tailscale-oauth-client-secret",
    ))
    let sudo = try #require(calls.firstIndex { $0.hasPrefix("sudo ") })
    #expect(deleted > sudo)
    // The Caddy question follows devsite's own files and runs no program here.
    #expect(calls[(deleted + 1)...].filter { !$0.hasPrefix("security ") } == [])
    #expect(!devsite.secretKept)
    #expect(devsite.api.readCount == 1)
    #expect(devsite.api.clearCount == 0)
}

@Test func `uninstall removes the root files of a dnsmasq launchd has not loaded, with no bootout`() throws {
    let devsite = try UninstallMachine(DevsiteParts(dnsmasqLoaded: false))
    let result = devsite.uninstall()
    #expect(result.status == 0)
    let script = devsite.sudoScripts.first ?? ""
    #expect(!script.contains("bootout"))
    #expect(script.contains("rm -f"))
}

@Test func `uninstall on a machine with only the node's files runs no sudo`() throws {
    let devsite = try UninstallMachine(DevsiteParts(dnsmasq: false, secret: false))
    let result = devsite.uninstall()
    #expect(result.status == 0)
    #expect(result.stdout.contains("Step 2 of 2"))
    #expect(!result.programs.contains("sudo"))
    #expect(!result.calls.contains { $0.hasPrefix("security delete-generic-password") })
}

@Test func `uninstall on a machine with nothing of devsite's and nothing to ask about says so and exits 0`() throws {
    let devsite = try UninstallMachine(DevsiteParts(
        node: false,
        dnsmasq: false,
        secret: false,
        caddyfile: "",
        devsiteFiles: false,
        installed: false,
        running: .none,
    ))
    let result = devsite.uninstall()
    #expect(result.status == 0)
    #expect(result.stdout.contains("Nothing to remove: devsite has no files on this machine."))
    #expect(!result.programs.contains("sudo"))
    #expect(!result.calls.contains { $0.contains(" bootout ") })
}

@Test func `uninstall answered n changes nothing`() throws {
    let devsite = try UninstallMachine()
    let result = devsite.uninstall(["n"])
    #expect(result.status == 1)
    #expect(result.stderr.contains("Stopped — nothing changed."))
    #expect(!result.programs.contains("sudo"))
    #expect(!result.calls.contains { $0.contains(" bootout ") })
    #expect(FileManager.default.fileExists(atPath: devsite.supportDir))
    #expect(devsite.caddyfileText.contains("import devsite.d/*.caddy # devsite"))
    #expect(devsite.nodeRuns)
}

@Test func `uninstall with no terminal to ask on changes nothing and exits 1`() throws {
    let devsite = try UninstallMachine()
    let result = devsite.uninstallWithNoTerminal()
    #expect(result.status == 1)
    #expect(result.stderr.contains("cannot ask for confirmation; nothing changed"))
    #expect(FileManager.default.fileExists(atPath: devsite.supportDir))
}

@Test func `uninstall stops before it removes a file when another process holds the node's port`() throws {
    let devsite = try UninstallMachine(DevsiteParts(running: .holdsPort))
    let result = devsite.uninstall()
    #expect(result.status == 1)
    #expect(result.stderr.contains("and devsite.app did not start it"))
    #expect(FileManager.default.fileExists(atPath: devsite.supportDir))
}

@Test func `a sudo call that fails stops uninstall: the secret stays, and nothing reads as removed`() throws {
    let devsite = try UninstallMachine()
    devsite.machine.fake("sudo", "exit 1")
    let result = devsite.uninstall()
    #expect(result.status == 1)
    #expect(devsite.secretKept)
    #expect(!result.calls.contains { $0.hasPrefix("security delete-generic-password") })
    #expect(!result.stdout.contains(ownFilesRemoved))
    #expect(result.stderr.contains("devsite uninstall stopped: the sudo call failed"))
}

@Test func `uninstall removes the firewall entries devsite's dnsmasq watcher added that the firewall still lists`(
) throws {
    let devsite = try UninstallMachine(DevsiteParts())
    let machine = devsite.machine
    let added = "\(machine.systemRoot)/Library/Application Support/devsite/dnsmasq-firewall-added"
    // 2.93 twice: the watcher added it again after its entry was removed.
    let record = ["2.92", "2.93", "2.93"].map { "/opt/homebrew/Cellar/dnsmasq/\($0)/sbin/dnsmasq\n" }.joined()
    write(record, to: added)
    machine.fake("/usr/libexec/ApplicationFirewall/socketfilterfw", """
    [ "$1" = --listapps ] &&
      printf '3 : /opt/homebrew/Cellar/dnsmasq/2.93/sbin/dnsmasq \\n\\t(Allow incoming connections)\\n'
    exit 0
    """)
    let result = devsite.uninstall()
    #expect(result.status == 0)
    let script = devsite.sudoScripts.first ?? ""
    let remove = "socketfilterfw --remove /opt/homebrew/Cellar/dnsmasq/2.93/sbin/dnsmasq"
    #expect(script.components(separatedBy: remove).count == 2)
    #expect(!script.contains("2.92"))
}

@Test func `uninstall stops the Caddy firewall watcher, removes the firewall entries it added, and deletes its files`(
) throws {
    let devsite = try UninstallMachine(DevsiteParts(caddyFirewall: true))
    let machine = devsite.machine
    let added = "\(machine.prefix)/Cellar/caddy/2.11.9/bin/caddy"
    let users = "/Applications/Other.app"
    write("\(added)\n\(users)\n", to: "\(machine.systemRoot)/Library/Application Support/devsite/caddy-firewall-added")
    machine.fake("/usr/libexec/ApplicationFirewall/socketfilterfw", """
    [ "$1" = --listapps ] && printf '1 : \(added) \\n\\t(Allow incoming connections)\\n'
    true
    """)
    let result = devsite.uninstall()
    #expect(result.stdout.contains(
        "stop devsite's Caddy firewall watcher and remove its LaunchDaemon and root files  [sudo]",
    ))
    let script = devsite.sudoScripts.first ?? ""
    #expect(script.contains("\(machine.socketfilterfw) --remove \(added)"))
    #expect(!script.contains("--remove \(users)"))
    #expect(!FileManager.default.fileExists(atPath: machine.caddyFirewallPlist))
    #expect(!FileManager.default.fileExists(atPath: machine.caddyFirewallWatcher))
    #expect(result.status == 0)
}

@Test func `uninstall on a machine with the Caddy firewall watcher and no dnsmasq of devsite's names no dnsmasq`(
) throws {
    let devsite = try UninstallMachine(DevsiteParts(dnsmasq: false, caddyFirewall: true))
    let result = devsite.uninstall()
    #expect(result.status == 0)
    let plan = before(removeQuestion, in: result.stdout)
    #expect(plan.contains("stop devsite's Caddy firewall watcher"))
    #expect(!plan.contains("dnsmasq"))
    let script = devsite.sudoScripts.first ?? ""
    #expect(!script.contains("dnsmasq"))
    let rootDir = (devsite.machine.caddyFirewallWatcher as NSString).deletingLastPathComponent
    #expect(!FileManager.default.fileExists(atPath: rootDir))
}
