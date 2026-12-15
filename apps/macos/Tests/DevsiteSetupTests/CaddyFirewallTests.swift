// The macOS firewall and Homebrew's Caddy (#250): the firewall keys an entry on the Cellar path, which a `brew upgrade` changes, and it drops every connection from another machine to a Caddy it does not list, with no prompt under launchd.
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

/// Homebrew's Caddy 2.11.9 under the machine's prefix: the opt path the running Caddy names links to its Cellar path. The Cellar path with symlinks resolved, as the firewall keys it.
private func homebrewCaddy(_ machine: Machine) throws -> String {
    let cellar = "\(machine.prefix)/Cellar/caddy/2.11.9/bin"
    let link = "\(machine.prefix)/opt/caddy/bin/caddy"
    try FileManager.default.createDirectory(atPath: cellar, withIntermediateDirectories: true)
    write("", to: "\(cellar)/caddy")
    try FileManager.default.removeItem(atPath: link)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "\(cellar)/caddy")
    return resolvedPath("\(cellar)/caddy")
}

/// A macOS firewall that is on and lists `entries`, each a path and Allow or Block; `--add` lists a path as blocked, `--unblockapp` allows a listed one, and `--remove` drops one.
private func firewall(_ machine: Machine, _ entries: [(String, String)]) {
    let list = "\(machine.dir)/firewall-list"
    write(entries.map { "\($0.0)\t\($0.1)\n" }.joined(), to: list)
    machine.fake("/usr/libexec/ApplicationFirewall/socketfilterfw", """
    list='\(list)'
    edit() { /usr/bin/awk -F '\\t' -v OFS='\\t' -v p="$2" "$1" "$list" > "$list.new" && /bin/mv "$list.new" "$list"; }
    case "$1" in
    --getglobalstate) echo 'Firewall is enabled. (State = 1)' ;;
    --listapps)
      i=0
      while IFS="$(printf '\\t')" read -r path state; do
        i=$((i + 1))
        printf '%s : %s \\n\\t(%s incoming connections)\\n' "$i" "$path" "$state"
      done < "$list" ;;
    --add) printf '%s\\tBlock\\n' "$2" >> "$list" ;;
    --unblockapp) edit '$1 == p { $2 = "Allow" } 1' "$2" ;;
    --remove) edit '$1 != p' "$2" ;;
    esac
    """)
}

private func machineWithCaddy() throws -> (Machine, String) {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    return try (machine, homebrewCaddy(machine))
}

private let label = "the macOS firewall lets other machines reach Caddy"
/// The Cellar path of the Caddy before the upgrade, which Homebrew deleted.
private func oldCaddy(_ machine: Machine) -> String {
    "\(machine.prefix)/Cellar/caddy/2.11.2/bin/caddy"
}

@Test func `a firewall that allows only the Caddy Cellar path before an upgrade: doctor is red`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(oldCaddy(machine), "Allow")])
    let result = machine.run()
    #expect(result.stdout.contains("✗ \(label) — it does not list \(real)"))
    #expect(result.status == 1)
}

@Test func `a firewall that lists Caddy's Cellar path as blocked: red, naming the block`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Block")])
    let result = machine.run()
    #expect(result.stdout.contains("✗ \(label) — it blocks \(real)"))
}

@Test func `a firewall that allows Caddy's Cellar path: green`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Allow")])
    let result = machine.run()
    #expect(result.stdout.contains("✓ \(label)"))
}

@Test func `setup adds and allows Caddy's Cellar path, and drops the entry of a Cellar path that is gone`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(oldCaddy(machine), "Allow")])
    machine.fake("sudo", "shift 3\nexec /bin/sh \"$@\"")
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 1: let other machines reach Caddy through the macOS firewall  [sudo]"))
    #expect(result.stdout.contains("  sudo \(machine.socketfilterfw) --remove \(oldCaddy(machine))"))
    #expect(result.stdout.contains("  sudo \(machine.socketfilterfw) --add \(real)"))
    #expect(result.stdout.contains("  sudo \(machine.socketfilterfw) --unblockapp \(real)"))
    let after = try #require(result.stdout.components(separatedBy: "Checks after this run").last)
    #expect(after.contains("✓ \(label)"))
    #expect(readText("\(machine.dir)/firewall-list") == "\(real)\tAllow\n")
    #expect(result.status == 0)
}

/// lsof names `program` as the running Caddy's executable, as it names a program Homebrew deleted under a Caddy that still runs.
private func caddyRunsProgram(_ machine: Machine, _ program: String) {
    machine.fake("lsof", "printf 'p701\\nftxt\\nn\(program)\\n'")
}

private let runningLabel = "the running Caddy is the installed one"

@Test func `a Caddy that runs a program Homebrew deleted in an upgrade: doctor is red`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Allow")])
    let old = "\(machine.prefix)/Cellar/caddy/2.11.7/bin/caddy"
    caddyRunsProgram(machine, old)
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ \(runningLabel) — pid 701 runs \(old), which no longer exists, so the macOS firewall drops "
            + "other machines' connections to it",
    ))
    #expect(result.status == 1)
}

@Test func `a Caddy that runs the installed program: green`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Allow")])
    caddyRunsProgram(machine, real)
    let result = machine.run()
    #expect(result.stdout.contains("✓ \(runningLabel)"))
}

@Test func `setup restarts a Caddy that runs a program Homebrew deleted`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Allow")])
    caddyRunsProgram(machine, "\(machine.prefix)/Cellar/caddy/2.11.7/bin/caddy")
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 1: restart Caddy, so it runs the installed program"))
    #expect(result.calls.contains("brew services restart caddy"))
}

private let watcherLabel = "devsite's Caddy firewall watcher and LaunchDaemon are up to date"

@Test func `a firewall that is on with no Caddy firewall watcher: doctor is red, with init as the fix`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Allow")])
    try FileManager.default.removeItem(atPath: machine.caddyFirewallWatcher)
    try FileManager.default.removeItem(atPath: machine.caddyFirewallPlist)
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ \(watcherLabel) — it is not installed, so a `brew upgrade` of Caddy cuts other machines off until init runs",
    ))
    #expect(result.status == 1)
}

@Test func `a Caddy firewall watcher from another devsite version: red`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Allow")])
    write("#!/bin/zsh -f\n# an older watcher\n", to: machine.caddyFirewallWatcher)
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ \(watcherLabel) — \(machine.caddyFirewallWatcher) is from another devsite version",
    ))
}

@Test func `a Caddy firewall watcher as this devsite writes it: green`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Allow")])
    let result = machine.run()
    #expect(result.stdout.contains("✓ \(watcherLabel)"))
    #expect(result.status == 0)
}

@Test func `a Caddy that is not Homebrew's gets no Caddy firewall watcher line`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.caddyProcess("/usr/local/bin/caddy run --config \(machine.caddyfile)")
    let result = machine.run()
    #expect(!result.stdout.contains(watcherLabel))
}

@Test func `setup writes the Caddy firewall watcher root-owned and loads its LaunchDaemon in the one sudo call`(
) throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Allow")])
    try FileManager.default.removeItem(atPath: machine.caddyFirewallWatcher)
    try FileManager.default.removeItem(atPath: machine.caddyFirewallPlist)
    machine.sudoRunsScript()
    machine.fake("launchctl", "[ \"$1\" = print ] && exit 113; exit 0")
    let dry = machine.run(["setup", "--dry-run"])
    #expect(dry.stdout.contains("+++ \(machine.caddyFirewallWatcher)"))
    #expect(dry.stdout
        .contains("+coproc ${DEVSITE_NOTIFYUTIL:-/usr/bin/notifyutil} -R -w ai.den.devsite.caddy-firewall"))
    #expect(dry.stdout.contains("+\t\t<string>\(machine.prefix)</string>"))
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 1: run devsite's Caddy firewall watcher  [sudo]"))
    #expect(result.calls.contains("launchctl bootstrap system \(machine.caddyFirewallPlist)"))
    #expect(readText(machine.caddyFirewallWatcher) == renderCaddyFirewallWatcher())
    let after = try #require(result.stdout.components(separatedBy: "Checks after this run").last)
    #expect(after.contains("✓ \(watcherLabel)"))
    #expect(result.status == 0)
}

@Test func `setup restarts a loaded Caddy firewall watcher whose script changed, with no new LaunchDaemon`() throws {
    let (machine, real) = try machineWithCaddy()
    firewall(machine, [(real, "Allow")])
    write("#!/bin/zsh -f\n# an older watcher\n", to: machine.caddyFirewallWatcher)
    machine.sudoRunsScript()
    machine.fake("launchctl", "exit 0")
    let result = machine.run(["setup"], typing: "y")
    #expect(result.calls.contains("launchctl kickstart -k system/ai.den.devsite.caddy-firewall"))
    #expect(!result.calls.contains { $0.hasPrefix("launchctl bootstrap") })
    #expect(result.status == 0)
}
