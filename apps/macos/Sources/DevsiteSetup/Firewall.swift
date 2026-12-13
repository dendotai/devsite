// The macOS firewall, as the setup, `doctor`, and `uninstall` read it through socketfilterfw: its state and its list of programs need no root, a change to the list does.
import DevsiteNode
import Foundation

/// The path with symlinks resolved, as the firewall keys an entry and zsh's `:A` gives it; URL's resolvingSymlinksInPath drops a leading /private. The path itself when it does not exist.
func resolvedPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

extension Context {
    var socketfilterfw: String {
        systemPath("usr", "libexec", "ApplicationFirewall", "socketfilterfw")
    }

    var firewallOn: Bool {
        let state = exec(socketfilterfw, ["--getglobalstate"])
        return state.status == 0 && state.out.contains("enabled")
    }

    func firewallList() -> [(path: String, allowed: Bool)] {
        parseFirewallList(exec(socketfilterfw, ["--listapps"]).out)
    }

    /// Reads the list, not `--getappblocked`, which reads a path the firewall does not list as permitted: the firewall blocks such a program when it is ad-hoc signed and runs under launchd, as Homebrew's are, with no prompt (#252, #250). real: the program's resolved path.
    func firewallListCheck(_ label: String, _ real: String, repair: Repair) -> Check {
        switch firewallList().first(where: { $0.path == real })?.allowed {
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
        let listed = firewallList().contains { $0.path == resolvedPath(program) }
        return (listed ? [] : [RootCommand([socketfilterfw, "--add", program])])
            + [RootCommand([socketfilterfw, "--unblockapp", program])]
    }
}
