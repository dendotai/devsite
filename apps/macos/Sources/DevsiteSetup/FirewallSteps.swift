// What the setup and `doctor` check in the macOS firewall's list, and the root commands that change it.
import DevsiteMachine

extension Context {
    var firewall: Firewall {
        Firewall(env: env)
    }

    /// Reads the list, not `--getappblocked`, which reads a path the firewall does not list as permitted: the firewall blocks such a program when it is ad-hoc signed and runs under launchd, as Homebrew's are, with no prompt (#252, #250). real: the program's resolved path.
    func firewallListCheck(_ label: String, _ real: String, repair: Repair) -> Check {
        switch firewall.list.first(where: { $0.path == real })?.allowed {
        case true?:
            .green(label)
        case false?:
            .red(label, "it blocks \(real)", fix: initFix, repair: repair)
        case nil:
            .red(label, "it does not list \(real)", fix: initFix, repair: repair)
        }
    }

    /// The root commands that let `program` take incoming connections: `--unblockapp` changes an entry and adds none, and the firewall keys an entry on the resolved path (#252).
    func firewallAllowCommands(_ program: String) -> [RootCommand] {
        let listed = firewall.list.contains { $0.path == resolvedPath(program) }
        return (listed ? [] : [RootCommand([firewall.program, "--add", program])])
            + [RootCommand([firewall.program, "--unblockapp", program])]
    }
}

/// The path itself when it does not exist.
func resolvedPath(_ path: String) -> String {
    realpath(path) ?? path
}
