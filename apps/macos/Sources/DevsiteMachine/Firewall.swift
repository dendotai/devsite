// The macOS firewall, read through socketfilterfw: its state and its list of programs need no root, a change to the list does. devsite's root watchers read the same list in zsh.
import Foundation

package struct FirewallEntry: Sendable {
    /// The program's path with every link resolved.
    package let path: String
    package let allowed: Bool
}

package struct Firewall: Sendable {
    let env: [String: String]

    package init(env: [String: String]) {
        self.env = env
    }

    package var program: String {
        systemPath(env, ["usr", "libexec", "ApplicationFirewall", "socketfilterfw"])
    }

    private func ask(_ args: [String]) -> ProgramResult {
        ProgramCall(program, args, env: env, seconds: TimeLimit.read).runNow()
    }

    package var isOn: Bool {
        ask(["--getglobalstate"]).succeeded?.contains("enabled") == true
    }

    package var list: [FirewallEntry] {
        parseFirewallList(ask(["--listapps"]).out)
    }

    /// `--getappblocked` reads a path the list lacks as permitted, and so does a signed program the firewall lets through while it lists it as blocked.
    package func blocks(_ path: String) -> Bool {
        ask(["--getappblocked", path]).out.contains("is blocked")
    }
}

/// The files that hold the paths devsite added to the firewall's list, one per line, so `uninstall` removes them and leaves every other entry. Each writer has its own, beside devsite's root scripts.
package enum FirewallRecord: String, CaseIterable, Sendable {
    case setup = "setup-firewall-added"
    case dnsmasqWatcher = "dnsmasq-firewall-added"
    case caddyWatcher = "caddy-firewall-added"

    package func path(_ env: [String: String]) -> String {
        "\(rootFilesDir(env))/\(rawValue)"
    }
}

/// The programs `socketfilterfw --listapps` prints, and whether each may take incoming connections.
func parseFirewallList(_ text: String) -> [FirewallEntry] {
    let lines = text.components(separatedBy: "\n")
    return lines.indices.compactMap { index in
        guard let match = lines[index].wholeMatch(of: /\d+ : (.+?)\s*/) else { return nil }
        let allowed = lines.indices.contains(index + 1) && lines[index + 1].contains("Allow incoming")
        return FirewallEntry(path: String(match.1), allowed: allowed)
    }
}
