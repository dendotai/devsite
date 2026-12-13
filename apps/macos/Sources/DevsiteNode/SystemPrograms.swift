// What the node and the machine commands both read of this Mac: paths outside the home, Homebrew, and the macOS firewall's list. DEVSITE_SYSTEM_ROOT and DEVSITE_BREW_PREFIX point both at scratch folders in tests.
import Foundation

/// A path outside the home: root-owned files, /Applications, and the programs devsite runs by their full path.
public func systemPath(_ env: [String: String], _ parts: [String]) -> String {
    let root = env["DEVSITE_SYSTEM_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? "/"
    return parts.reduce(root) { ($0 as NSString).appendingPathComponent($1) }
}

/// The environment with Homebrew's bin directories after PATH: launchd gives the node no shell PATH, and over `ssh <machine> <command>` PATH is only /usr/bin:/bin:/usr/sbin:/sbin.
public func withHomebrewPath(_ env: [String: String]) -> [String: String] {
    let given = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
    let homebrew = [systemPath(env, ["opt", "homebrew", "bin"]), systemPath(env, ["usr", "local", "bin"])]
    return env.merging(["PATH": (given + homebrew.filter { !given.contains($0) }).joined(separator: ":")]) { $1 }
}

/// DEVSITE_BREW_PREFIX in place of `brew --prefix`; nil with no Homebrew on this machine.
public func brewPrefix(_ env: [String: String]) -> String? {
    if let prefix = env["DEVSITE_BREW_PREFIX"], !prefix.isEmpty {
        return prefix
    }
    let prefix = runNow("brew", ["--prefix"], env: withHomebrewPath(env), seconds: 10)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return prefix.flatMap { $0.isEmpty ? nil : $0 }
}

/// The path with every link resolved; nil when it does not exist.
public func realpath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// The programs `socketfilterfw --listapps` prints, and whether each may take incoming connections. devsite's root watchers read the same lines in zsh.
public func parseFirewallList(_ text: String) -> [(path: String, allowed: Bool)] {
    let lines = text.components(separatedBy: "\n")
    return lines.indices.compactMap { index in
        guard let match = lines[index].wholeMatch(of: /\d+ : (.+?)\s*/) else { return nil }
        let allowed = lines.indices.contains(index + 1) && lines[index + 1].contains("Allow incoming")
        return (String(match.1), allowed)
    }
}
