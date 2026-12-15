// The checks of this machine that `doctor` reads reach `devsite setup`, a launch from Finder, and the start after an update too: the HTTPS request over the Tailscale IP, and the node's listeners on the Tailscale IPs. No setup step fixes either.
import Foundation
import Testing

private let httpsLabel = "other machines reach web.internal on this machine's Tailscale IP"
private let listenerLabel = "the devsite node listens for other machines on \(tailscaleIp):47380"

/// A set-up machine with Tailscale up and web running, where every check is green.
private func tailnetMachine(status: [String: Any] = [:], curl: String = "printf 200") throws -> Machine {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(projects: ["web": ["live": "true"]], status: status, peers: [])
    machine.tailnet(DnsNet())
    machine.fake("curl", curl)
    machine.fake("open", "exit 0")
    return machine
}

private func httpsRed() throws -> Machine {
    try tailnetMachine(curl: "printf 000; exit 35")
}

private func listenerRed() throws -> Machine {
    try tailnetMachine(status: ["tailnetListeners": [["address": "\(tailscaleIp):47380", "error": "EACCES"]]])
}

/// The check that is red on a machine where every other check is green.
private enum TailnetFault: CaseIterable {
    case https, listener

    func machine() throws -> Machine {
        switch self {
        case .https: try httpsRed()
        case .listener: try listenerRed()
        }
    }
}

private func openCalls(_ result: Run) -> [String] {
    result.calls.filter { $0.hasPrefix("open ") }
}

@Test func `only the HTTPS check red: the setup shows it red and says that no step fixes it`() throws {
    let result = try httpsRed().run(["setup"])
    #expect(result.stdout.contains("✗ \(httpsLabel) — the connection to \(tailscaleIp):443 closed"))
    #expect(!result.stdout.contains("Nothing to do"))
    #expect(result.stdout.hasSuffix(
        "\nThe setup changed nothing: no step fixes the red check above. Follow the fix shown under it.\n",
    ))
    #expect(result.status == 0)
}

@Test func `the HTTPS check's fix in the setup does not send the user back to the setup`() throws {
    let machine = try httpsRed()
    let resolve = "web.internal:443:\(tailscaleIp)"
    let shows = "`curl -vk --resolve \(resolve) https://web.internal/` shows where the request stops"
    #expect(machine.run(["setup"]).stdout.contains("      fix: \(shows)\n"))
    #expect(machine.run().stdout.contains("      fix: run `bunx devsite init`; if this stays red, \(shows)\n"))
}

@Test func `only a listener check red: the setup shows it red and says that no step fixes it`() throws {
    let result = try listenerRed().run(["setup"])
    #expect(result.stdout.contains("✗ \(listenerLabel) — the listen failed (EACCES)"))
    #expect(!result.stdout.contains("Nothing to do"))
    #expect(result.stdout.contains("no step fixes the red check above"))
}

@Test func `--dry-run with a red check no step fixes says so`() throws {
    let result = try httpsRed().run(["setup", "--dry-run"])
    #expect(!result.stdout.contains("nothing to do"))
    #expect(result.stdout.contains(
        "--dry-run: no step fixes the red check above. Follow the fix shown under it.\n",
    ))
}

@Test func `a run that leaves a red check no step fixes says so after its checks`() throws {
    let machine = try httpsRed()
    machine.removeWatcher()
    machine.sudoRunsScript()
    let result = machine.run(["setup"], typing: "y")
    let after = try #require(result.stdout.components(separatedBy: "Checks after this run").last)
    #expect(after.contains("✓ devsite's Caddy firewall watcher and LaunchDaemon are up to date"))
    #expect(after.contains("✗ \(httpsLabel)"))
    #expect(after
        .hasSuffix("\nThe steps are done, but no step fixes the red check above. Follow the fix shown under it.\n"))
}

@Test(arguments: TailnetFault.allCases)
private func `one of the two checks red: a launch from Finder opens Terminal`(fault: TailnetFault) throws {
    let result = try fault.machine().run(["opened-from-finder"])
    #expect(openCalls(result).first?.hasPrefix("open -a Terminal ") == true)
}

@Test(arguments: TailnetFault.allCases)
private func `one of the two checks red: the start after an update opens nothing`(fault: TailnetFault) throws {
    let machine = try fault.machine()
    write("", to: "\(machine.home)/Library/Application Support/devsite/update-installed")
    #expect(openCalls(machine.run(["after-update"])) == [])
}

@Test func `every check green over the Tailscale IP: the setup has nothing to do`() throws {
    let result = try tailnetMachine().run(["setup"])
    #expect(result.stdout.contains("✓ \(httpsLabel)"))
    #expect(result.stdout.contains("Nothing to do: the setup changed nothing."))
}

private extension Machine {
    /// The Caddy firewall watcher's script is missing, which a setup step writes.
    func removeWatcher() {
        try? FileManager.default.removeItem(atPath: caddyFirewallWatcher)
    }
}

@Test func `a check that turns red only after the run and has a step: no line says that no step fixes it`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeStartsOnRegister(status: ["answersOnTailnet": false])
    machine.fake("/usr/libexec/ApplicationFirewall/socketfilterfw", """
    case "$1" in
    --getglobalstate) echo 'Firewall is enabled. (State = 1)' ;;
    --listapps) printf '\(machine.caddyAllowedEntry)' ;;
    --getappblocked) echo "Incoming connection to $2 is blocked " ;;
    esac
    """)
    let after = afterRun(machine.run(["setup"], typing: "y"))
    #expect(after.contains("✗ the macOS firewall lets other machines reach the devsite node"))
    #expect(after.contains("      fix: run `bunx devsite init`\n"))
    #expect(!after.contains("o step fixes"))
}

@Test func `a step handed to the user and a red check no step fixes: the setup says so after its next steps`() throws {
    let machine = try httpsRed()
    machine.settings(["caddy": ["run": "manual"]])
    machine.caddyAnswers(routes: [nodeRoute()])
    machine.staleRoute()
    let after = afterRun(machine.run(["setup"], typing: "y"))
    #expect(after.contains("waits on step 2 below"))
    #expect(after.contains("✗ \(httpsLabel)"))
    #expect(after.hasSuffix("\nNo step fixes the red check above. Follow the fix shown under it.\n"))
}
