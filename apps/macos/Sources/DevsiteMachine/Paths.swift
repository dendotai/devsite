// Where devsite's files and the system's programs sit on this machine, and the few ways devsite reads and writes a file.
import Foundation

/// A path outside the home: root-owned files, /Applications, and the programs devsite runs by their full path.
package func systemPath(_ env: [String: String], _ parts: [String]) -> String {
    parts.reduce(env.devsite.systemRoot ?? "/") { ($0 as NSString).appendingPathComponent($1) }
}

package func userHome(_ env: [String: String]) -> String {
    env.devsite.userHome ?? FileManager.default.homeDirectoryForCurrentUser.path
}

/// A directory as a page or a log line names it: `~` for the home.
package func shownDir(_ env: [String: String], _ dir: String) -> String {
    let home = userHome(env)
    return dir == home || dir.hasPrefix("\(home)/") ? "~" + dir.dropFirst(home.count) : dir
}

/// devsite's directory in the user's Application Support: the node's state, the settings, and the update's marker.
package func supportDir(_ env: [String: String]) -> String {
    "\(userHome(env))/Library/Application Support/devsite"
}

package func settingsFile(_ env: [String: String]) -> String {
    "\(supportDir(env))/config.json"
}

/// The log the node writes itself when the app's agent starts it with `--log`.
package func nodeLogFile(_ env: [String: String]) -> String {
    "\(userHome(env))/Library/Logs/devsite/node.log"
}

/// The directory of devsite's root-owned files: its two root watchers run as root, so their files sit outside the home.
package func rootFilesDir(_ env: [String: String]) -> String {
    systemPath(env, ["Library", "Application Support", "devsite"])
}

package func dnsmasqConf(_ env: [String: String]) -> String {
    "\(rootFilesDir(env))/dnsmasq.conf"
}

/// Caddy's admin API.
package func caddyAdminUrl(_ env: [String: String]) -> String {
    env.devsite.caddyAdmin ?? "http://localhost:2019"
}

/// The path with every link resolved, as the firewall keys an entry and zsh's `:A` gives it; nil when it does not exist. URL's resolvingSymlinksInPath drops a leading /private.
package func realpath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// As above; the path itself when it does not exist.
package func resolvedPath(_ path: String) -> String {
    realpath(path) ?? path
}

/// A file's text, or nil when it cannot be read.
package func readText(_ path: String) -> String? {
    try? String(contentsOfFile: path, encoding: .utf8)
}

package func exists(_ path: String) -> Bool {
    FileManager.default.fileExists(atPath: path)
}

/// Appends to the file, and creates it and its directory when missing.
package func appendText(_ text: String, to file: String) {
    if let handle = FileHandle(forWritingAtPath: file) {
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try? handle.close()
    } else {
        try? FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
        )
        FileManager.default.createFile(atPath: file, contents: Data(text.utf8))
    }
}
