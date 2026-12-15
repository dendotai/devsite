// The macOS firewall entries devsite adds (#290): the setup's own go to a record, and `devsite uninstall` removes each recorded entry and no other. The built program runs the setup and then uninstall on one scratch machine.
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

/// A machine whose firewall lets neither Caddy nor the devsite node through, with `entries` on its list; the node answers until devsite.app's unregister stops it.
private func blockedMachine(_ entries: (Machine) -> [(String, String)]) throws -> Machine {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeStartsOnRegister(status: ["answersOnTailnet": false])
    write("", to: machine.nodeUp)
    machine.firewall(entries(machine))
    machine.sudoRunsScript()
    // No watcher of devsite's is loaded.
    machine.fake("launchctl", "[ \"$1\" = print ] && exit 113; exit 0")
    return machine
}

private extension Machine {
    /// The running Caddy's program, as the firewall keys it.
    var caddyProgram: String {
        resolvedPath("\(prefix)/opt/caddy/bin/caddy")
    }

    var setupRecord: String {
        "\(systemRoot)/Library/Application Support/devsite/setup-firewall-added"
    }

    /// Removes devsite's own files and leaves the Caddy config.
    func uninstall() -> Run {
        let keys = ["y", "n"] + Array(repeating: "\r", count: 8)
        return run(["uninstall"], input: Input(keys: keys.map { (prompt: "] ", keys: $0) }))
    }
}

private let other = "/Applications/Other.app"

@Test func `uninstall removes the firewall entries the setup added for Caddy and for the devsite node`() throws {
    let machine = try blockedMachine { _ in [(other, "Allow")] }
    let setup = machine.run(["setup"], typing: "y")
    #expect(setup.status == 0)
    #expect(readText(machine.firewallList) == """
    \(other)\tAllow
    \(machine.nodeProgram)\tAllow
    \(machine.caddyProgram)\tAllow

    """)
    #expect(readText(machine.setupRecord) == "\(machine.nodeProgram)\n\(machine.caddyProgram)\n")
    let uninstall = machine.uninstall()
    #expect(uninstall.status == 0)
    let step = "remove the macOS firewall entries devsite added  [sudo]"
    #expect(uninstall.stdout.contains(step))
    #expect(readText(machine.firewallList) == "\(other)\tAllow\n")
    #expect(!exists((machine.setupRecord as NSString).deletingLastPathComponent))
}

@Test func `a firewall entry that was there before devsite stays after uninstall`() throws {
    let machine = try blockedMachine { [($0.nodeProgram, "Block"), ($0.caddyProgram, "Block")] }
    #expect(machine.run(["setup"], typing: "y").status == 0)
    let allowed = "\(machine.nodeProgram)\tAllow\n\(machine.caddyProgram)\tAllow\n"
    #expect(readText(machine.firewallList) == allowed)
    let uninstall = machine.uninstall()
    #expect(uninstall.status == 0)
    #expect(!uninstall.stdout.contains("firewall entries"))
    #expect(readText(machine.firewallList) == allowed)
}

@Test func `a removal of a firewall entry that fails keeps the record, so a second uninstall removes the entry`(
) throws {
    let machine = try blockedMachine { _ in [(other, "Allow")] }
    #expect(machine.run(["setup"], typing: "y").status == 0)
    write("", to: machine.firewallRemoveFails)
    let first = machine.uninstall()
    #expect(first.status == 1)
    #expect(first.stderr.contains("the sudo call failed. Run `bunx devsite uninstall` again."))
    #expect(readText(machine.setupRecord) == "\(machine.nodeProgram)\n\(machine.caddyProgram)\n")
    try FileManager.default.removeItem(atPath: machine.firewallRemoveFails)
    #expect(machine.uninstall().status == 0)
    #expect(readText(machine.firewallList) == "\(other)\tAllow\n")
    #expect(!exists((machine.setupRecord as NSString).deletingLastPathComponent))
}
