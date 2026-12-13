// The macOS firewall, as the setup, `doctor`, and `uninstall` read it through socketfilterfw: its state and its list of programs need no root, a change to the list does.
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

    /// The programs the firewall lists, and whether each may take incoming connections. devsite's dnsmasq watcher reads the same `--listapps` lines in zsh, as root, with no devsite program to call.
    func firewallList() -> [(path: String, allowed: Bool)] {
        let lines = exec(socketfilterfw, ["--listapps"]).out.components(separatedBy: "\n")
        return lines.indices.compactMap { index in
            guard let match = lines[index].wholeMatch(of: /\d+ : (.+?)\s*/) else { return nil }
            let allowed = lines.indices.contains(index + 1) && lines[index + 1].contains("Allow incoming")
            return (String(match.1), allowed)
        }
    }
}
