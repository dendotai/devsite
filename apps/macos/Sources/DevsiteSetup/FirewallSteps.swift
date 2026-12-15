// What the setup and `doctor` check in the macOS firewall's list, and the root commands that change it.
import DevsiteMachine
import DevsiteSteps

extension Context {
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
