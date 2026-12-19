// `devsite setup` scenarios for the plan, the prompt, the sudo call, and the devsite node's steps: the built program run over a scratch machine (Tests/DevsiteSetupTests/Machine.swift).
import DevsiteMachine
@testable import DevsiteSetup
import DevsiteSteps
import Foundation
import Testing

/// A machine where every check is green: Caddy runs with devsite's route and the node answers.
private func setUpMachine() throws -> Machine {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    return machine
}

/// sudo runs its `sh -c` script, with no password, so a test sees each root step's command run.
private func sudoRuns(_ machine: Machine) {
    machine.fake("sudo", "shift 3\nexec /bin/sh \"$@\"")
}

/// The macOS firewall is on and blocks the node's runtime until `--unblockapp` lets it through. listed: the firewall lists the runtime; it always allows Caddy.
private func firewallBlocks(_ machine: Machine, listed: Bool = false) {
    let unblocked = "\(machine.dir)/unblocked"
    let node = listed ? "1 : \(machine.nodeProgram) \\n\\t(Block incoming connections)\\n" : ""
    let list = "printf '\(node)\(machine.caddyAllowedEntry)'"
    machine.fake("/usr/libexec/ApplicationFirewall/socketfilterfw", """
    case "$1" in
    --getglobalstate) echo 'Firewall is enabled. (State = 1)' ;;
    --listapps) \(list) ;;
    --getappblocked) [ -e '\(unblocked)' ] || echo "Incoming connection to $2 is blocked " ;;
    --unblockapp) /usr/bin/touch '\(unblocked)' ;;
    esac
    """)
}

@Test func `a set-up machine: nothing to do, no prompt, no sudo, exit 0`() throws {
    let machine = try setUpMachine()
    try machine.nodeAnswers()
    let before = machine.snapshot()
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("Nothing to do: the setup changed nothing."))
    #expect(!result.stdout.contains("Apply these changes?"))
    #expect(!result.programs.contains("sudo"))
    #expect(machine.snapshot() == before)
    #expect(result.status == 0)
}

@Test func `no node: the setup registers devsite.app's node as you, and the checks after go green`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("✗ the devsite node answers on 127.0.0.1:47380 — no answer"))
    #expect(result.stdout.contains("Step 1 of 1: start the devsite node at login, as you"))
    #expect(result.stdout.contains("Apply these changes? [Y/n] y"))
    let app = "\(machine.systemRoot)/Applications/devsite.app"
    #expect(result.calls.filter { ["launchctl", "open", "sudo"].contains($0.split(separator: " ")[0]) } == [
        "launchctl bootout gui/\(getuid())/ai.den.devsite.node",
        "open -W -a \(app) --args unregister",
        "open -W -a \(app) --args register",
    ])
    let after = try #require(result.stdout.components(separatedBy: "Checks after this run").last)
    #expect(after.contains("✓ the devsite node answers on 127.0.0.1:47380"))
    #expect(after.contains("✓ the devsite node runs from devsite.app, signed by devsite"))
    #expect(result.stdout.contains("From now on, run `bun dev` in any project; it needs no sudo."))
    #expect(result.status == 0)
}

@Test func `the Enter key takes the prompt's default, Y`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"], typing: "\r")
    #expect(result.stdout.contains("Apply these changes? [Y/n] y"))
    #expect(result.calls.contains { $0.hasSuffix("--args register") })
    #expect(result.status == 0)
}

@Test func `a key that is neither y nor n asks again`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"], typing: "xy")
    #expect(result.stdout.contains("Apply these changes? [Y/n] \nPress y or n.\n\nApply these changes? [Y/n] y\n"))
    #expect(result.status == 0)
}

@Test func `on a Russian layout the Y key answers yes: the plan runs`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"], typing: "н")
    #expect(result.stdout.contains("Apply these changes? [Y/n] y"))
    #expect(result.calls.contains { $0.hasSuffix("--args register") })
    #expect(result.status == 0)
}

@Test func `on a Russian layout the N key answers no: nothing runs`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"], typing: "т")
    #expect(result.stdout.contains("Apply these changes? [Y/n] n"))
    #expect(!result.programs.contains("open"))
    #expect(result.status == 1)
}

@Test func `a letter of a layout outside the table asks again, with a hint on the layout`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"], typing: "กy")
    #expect(result.stdout.contains(
        "Press y or n. A non-Latin layout types another letter, so switch to a Latin layout.",
    ))
    #expect(result.stdout.contains("Apply these changes? [Y/n] y"))
    #expect(result.status == 0)
}

@Test func `n answers no: nothing runs, exit 1`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"], typing: "n")
    #expect(result.stdout.contains("Apply these changes? [Y/n] n"))
    #expect(result.stderr.contains("Stopped — nothing changed."))
    #expect(!result.programs.contains("open"))
    #expect(result.status == 1)
}

@Test func `steps with no terminal to ask on: nothing changes, exit 1`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"])
    #expect(result.stderr.contains("stdin is not a TTY — cannot ask for confirmation; nothing changed."))
    #expect(!result.programs.contains("open"))
    #expect(result.status == 1)
}

@Test func `--dry-run prints the plan and runs no step`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup", "--dry-run"])
    #expect(result.stdout.contains("Plan\n  Step 1 of 1: start the devsite node at login, as you"))
    #expect(!result.programs.contains("open"))
    #expect(result.status == 0)
}

@Test func `a macOS firewall that blocks the node's runtime: one root step unblocks it in the one sudo call`() throws {
    let machine = try setUpMachine()
    try machine.nodeAnswers(status: ["answersOnTailnet": false])
    firewallBlocks(machine)
    machine.sudoRunsScript()
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains(
        "Step 1 of 1: let other machines reach the devsite node through the macOS firewall  [sudo]",
    ))
    let socketfilterfw = machine.socketfilterfw
    // --unblockapp alone adds no entry, so a runtime the firewall does not list is added first (#252).
    #expect(result.stdout.contains("  sudo \(socketfilterfw) --add \(machine.nodeProgram)"))
    #expect(result.stdout.contains("  sudo \(socketfilterfw) --unblockapp \(machine.nodeProgram)"))
    // An entry the setup adds goes to its record, for `uninstall` (#290).
    let dir = "\(machine.systemRoot)/Library/Application Support/devsite"
    #expect(result.stdout.contains(
        "     record the entry in \(dir)/setup-firewall-added, so `devsite uninstall` removes it\n",
    ))
    #expect(readText("\(dir)/setup-firewall-added") == "\(machine.nodeProgram)\n")
    let script = try #require(machine.sudoScripts(result).first)
    #expect(script.hasPrefix(
        "{ install -d -m 755 '\(dir)' && sh -c ",
    ))
    #expect(script.hasSuffix(
        " && \(socketfilterfw) --add \(machine.nodeProgram) && "
            + "\(socketfilterfw) --unblockapp \(machine.nodeProgram); } || failed=1; exit ${failed:-0}",
    ))
    #expect(result.programs.count { $0 == "sudo" } == 1)
    let after = try #require(result.stdout.components(separatedBy: "Checks after this run").last)
    #expect(after.contains("✓ the macOS firewall lets other machines reach the devsite node"))
    #expect(result.status == 0)
}

@Test func `a failed root step leaves the root steps after it to run, and the script fails`() throws {
    let dir = (realpath(NSTemporaryDirectory()) ?? NSTemporaryDirectory()) + "/devsite-root-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let script = rootScript([
        [["/usr/bin/false"], ["/usr/bin/touch", "\(dir)/skipped"]],
        [["/usr/bin/touch", "\(dir)/second step"]],
    ])
    let process = try Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
    process.waitUntilExit()
    #expect(!FileManager.default.fileExists(atPath: "\(dir)/skipped"))
    #expect(FileManager.default.fileExists(atPath: "\(dir)/second step"))
    #expect(process.terminationStatus == 1)
}

@Test func `a failed root step: the check stays red, names the step, and the setup exits 1`() throws {
    let machine = try setUpMachine()
    try machine.nodeAnswers(status: ["answersOnTailnet": false])
    firewallBlocks(machine)
    machine.fake("sudo", "exit 1")
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("""
    fix: read the output of the step "let other machines reach the devsite node through the macOS firewall" \
    above: it ran and this is still red
    """))
    #expect(result.status == 1)
}

@Test func `a machine with devsite 2.0's LaunchAgent: the setup removes it and its copied program`() throws {
    let machine = try setUpMachine()
    let plist = "\(machine.home)/Library/LaunchAgents/ai.den.devsite.node.plist"
    let program = "\(machine.home)/Library/Application Support/devsite/node/cli.js"
    write("<plist/>", to: plist)
    write("", to: program)
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"], typing: "y")
    #expect(!FileManager.default.fileExists(atPath: plist))
    #expect(!FileManager.default.fileExists(atPath: (program as NSString).deletingLastPathComponent))
    #expect(result.calls.last { $0.hasPrefix("open ") }?.hasSuffix("--args register") == true)
    #expect(result.status == 0)
}

@Test func `no devsite.app in /Applications: the node step stops before it stops the running node`() throws {
    let machine = try setUpMachine()
    let plist = "\(machine.home)/Library/LaunchAgents/ai.den.devsite.node.plist"
    write("<plist/>", to: plist)
    machine.removeApp()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stderr.contains(
        "\(machine.systemRoot)/Applications/devsite.app is missing. Run `bunx devsite init`, which installs it.",
    ))
    #expect(!result.programs.contains("launchctl"))
    #expect(!result.programs.contains("open"))
    #expect(FileManager.default.fileExists(atPath: plist))
    #expect(result.status == 1)
}

@Test func `a node that still answers after the stop: the step stops the setup and names its process`() throws {
    let machine = try setUpMachine()
    try machine.nodeAnswers(status: ["runtime": "/usr/local/bin/devsite-node"])
    machine.fake("launchctl", "exit 0")
    machine.fake("open", "exit 0")
    machine.env["DEVSITE_NODE_WAIT_MS"] = "300"
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stderr.contains(
        "process 4242 (devsite 0.0.0) holds 127.0.0.1:47380, and devsite.app did not start it. "
            + "Stop it, then run `bunx devsite init` again.",
    ))
    #expect(!result.calls.contains { $0.hasSuffix("--args register") })
    #expect(result.status == 1)
}

@Test func `a node that does not come up after the register: the setup stops and names the node's log`() throws {
    let machine = try setUpMachine()
    machine.fake("launchctl", "exit 0")
    machine.fake("open", "exit 0")
    machine.env["DEVSITE_NODE_WAIT_MS"] = "300"
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stderr.contains(
        "the devsite node did not answer within 0.3 s. See its log: \(machine.home)/Library/Logs/devsite/node.log",
    ))
    #expect(result.status == 1)
}

@Test func `the setup deletes the temp files a run that no longer runs left, and keeps a running one's`() throws {
    let machine = try setUpMachine()
    try machine.nodeAnswers()
    let ended = Process()
    ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try ended.run()
    ended.waitUntilExit()
    let dead = "\(machine.dir)/devsite.next.\(ended.processIdentifier).0"
    let live = "\(machine.dir)/devsite.next.\(getpid()).0"
    write("", to: dead)
    write("", to: live)
    let result = machine.run(["setup"])
    #expect(!FileManager.default.fileExists(atPath: dead))
    #expect(FileManager.default.fileExists(atPath: live))
    #expect(result.status == 0)
}

@Test func `as root, the setup stops and names the command to run as yourself`() throws {
    let machine = try setUpMachine()
    machine.env["DEVSITE_UID"] = "0"
    let result = machine.run(["setup"])
    #expect(result.stderr.contains("devsite setup is running as root."))
    #expect(result.stderr.contains("  bunx devsite init"))
    #expect(result.calls.isEmpty)
    #expect(result.status == 1)
}

@Test func `an unknown flag stops the setup with its usage`() {
    let result = Machine().run(["setup", "--dyr-run"])
    #expect(result.stderr.contains("usage: devsite setup [--dry-run]"))
    #expect(result.status == 1)
}

// MARK: - --peer-port

@Test func `--peer-port with a value that is not a port stops before any step, naming the value`() throws {
    let machine = try setUpMachine()
    let result = machine.run(["setup", "--peer-port", "Mac mini=52o11"])
    #expect(result.stderr.contains(
        "--peer-port takes <machine>=<port>, as `--peer-port 'Mac mini=52011'`; 52o11 is not a port (1-65535)",
    ))
    #expect(result.calls.isEmpty)
    #expect(result.status == 1)
}

@Test func `--peer-port has the node save the port for that machine`() throws {
    let machine = try setUpMachine()
    try machine.nodeAnswers(extra: ["/peer-ports": (200, "{}")])
    let result = machine.run(["setup", "--peer-port=Mac mini=52011"])
    #expect(result.stdout.contains("Saved port 52011 for Mac mini: this machine's node calls it there."))
    let saved = try #require(machine.nodeRequests.first { $0.hasPrefix("POST /peer-ports") })
    let body = try #require(JSONSerialization.jsonObject(
        with: Data(saved.dropFirst("POST /peer-ports ".count).utf8),
    ) as? [String: Any])
    #expect(body["machine"] as? String == "Mac mini")
    #expect(body["port"] as? Int == 52011)
    #expect(body["check"] as? Bool == false)
    #expect(result.status == 0)
}

@Test func `--peer-port with a machine the node refuses stops, with the node's reason`() throws {
    let machine = try setUpMachine()
    try machine.nodeAnswers(extra: [
        "/peer-ports": (400, json(["error": "Tailscale lists no machine of your user named Mac Studio"])),
    ])
    let result = machine.run(["setup", "--peer-port", "Mac Studio=52011"])
    #expect(result.stderr.contains("Tailscale lists no machine of your user named Mac Studio; nothing changed."))
    #expect(result.status == 1)
}

@Test func `--dry-run --peer-port only asks the node whether it would save the port`() throws {
    let machine = try setUpMachine()
    try machine.nodeAnswers(extra: ["/peer-ports": (200, "{}")])
    let result = machine.run(["setup", "--dry-run", "--peer-port", "Mac mini=52011"])
    #expect(result.stdout.contains("--dry-run: would save port 52011 for Mac mini."))
    #expect(machine.nodeRequests.contains { $0.hasPrefix("POST /peer-ports") && $0.contains("\"check\":true") })
    #expect(result.status == 0)
}

@Test func `--peer-port with no node saves the port once the node step starts the node`() throws {
    let machine = try setUpMachine()
    try machine.nodeStartsOnRegister()
    let result = machine.run(["setup", "--peer-port", "Mac mini=52011"], typing: "y")
    let registered = try #require(result.stdout.range(of: "Step 1 of 1: start the devsite node at login"))
    let saved = try #require(result.stdout.range(of: "Saved port 52011 for Mac mini"))
    #expect(registered.lowerBound < saved.lowerBound)
}

@Test func `a node runtime the firewall already lists: the firewall step only unblocks it`() throws {
    let machine = try setUpMachine()
    try machine.nodeAnswers(status: ["answersOnTailnet": false])
    firewallBlocks(machine, listed: true)
    sudoRuns(machine)
    let result = machine.run(["setup"], typing: "y")
    let socketfilterfw = machine.socketfilterfw
    #expect(result.stdout.contains("  sudo \(socketfilterfw) --unblockapp \(machine.nodeProgram)"))
    #expect(!result.stdout.contains("--add"))
    #expect(result.status == 0)
}
