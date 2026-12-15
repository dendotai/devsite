// What the setup and `doctor` check in the macOS firewall's list, the root commands that change it, and the removal of each entry devsite added.
import DevsiteMachine

/// One root step of uninstall. files: what it removes, which the plan names.
package struct RootRemoval {
    package let text: String
    package var files: [String]
    package var commands: [RootCommand]

    package init(text: String, files: [String], commands: [RootCommand]) {
        self.text = text
        self.files = files
        self.commands = commands
    }
}

/// The directory of devsite's root-owned files, which a root step makes before it writes there.
package func makeRootFilesDir(_ env: [String: String]) -> RootCommand {
    RootCommand(["install", "-d", "-m", "755", rootFilesDir(env)])
}

package extension Context {
    var firewall: Firewall {
        Firewall(env: env)
    }

    /// Reads the list, not `--getappblocked`, which reads a path the firewall does not list as permitted: the firewall blocks such a program when it is ad-hoc signed and runs under launchd, as Homebrew's are, with no prompt (#252, #250). real: the program's resolved path.
    func firewallListCheck(_ id: CheckId, _ label: String, _ real: String) -> Check {
        switch firewall.list.first(where: { $0.path == real })?.allowed {
        case true?:
            .green(id, label)
        case false?:
            .red(id, label, "it blocks \(real)", fix: initFix, hasStep: true)
        case nil:
            .red(id, label, "it does not list \(real)", fix: initFix, hasStep: true)
        }
    }

    /// The root commands that let `program` take incoming connections: `--unblockapp` changes an entry and adds none, and the firewall keys an entry on the resolved path (#252). An entry the setup adds goes to its record, for `uninstall`; one the list already holds is the user's.
    func firewallAllowCommands(_ program: String) -> [RootCommand] {
        let real = resolvedPath(program)
        let allow = RootCommand([firewall.program, "--unblockapp", program])
        guard !firewall.list.contains(where: { $0.path == real }) else { return [allow] }
        let record = FirewallRecord.setup.path(env)
        return [
            makeRootFilesDir(env),
            RootCommand([firewall.program, "--add", program]),
            RootCommand(
                ["sh", "-c", #"printf '%s\n' "$1" >> "$2""#, "sh", real, record],
                shown: "record the entry in \(record), so `devsite uninstall` removes it",
            ),
            allow,
        ]
    }

    /// Removes each firewall entry that the setup or one of devsite's root watchers recorded as its own, while the firewall still lists it, for `uninstall`; nil with none.
    func removeFirewallEntries() -> RootRemoval? {
        let recorded = Set(FirewallRecord.allCases.flatMap { record in
            (readText(record.path(env)) ?? "").split(separator: "\n").map(String.init)
        })
        guard !recorded.isEmpty else { return nil }
        let added = firewall.list.map(\.path).filter(recorded.contains)
        guard !added.isEmpty else { return nil }
        return RootRemoval(
            text: "remove the macOS firewall entries devsite added", files: added,
            commands: added.map { RootCommand([firewall.program, "--remove", $0]) },
        )
    }
}
