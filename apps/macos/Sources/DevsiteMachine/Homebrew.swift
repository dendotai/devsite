// Homebrew on this machine: its prefix, the program a formula installed, and the service it runs for Caddy.
import Foundation

/// What `brew --prefix` prints; nil with no Homebrew on this machine.
package func brewPrefix(_ env: [String: String]) -> String? {
    if let prefix = env.devsite.brewPrefix {
        return prefix
    }
    let prefix = ProgramCall("brew", ["--prefix"], env: env, seconds: TimeLimit.slow).runNow()
    return prefix.status == 0 && !prefix.out.isEmpty ? prefix.out : nil
}

/// The installed program of a formula and when Homebrew installed it; a process that started before then runs a program the upgrade or a reinstall replaced. Its status-change time, because a pour keeps the bottle's creation and modification times, from the day the bottle was built; any later change of the file's status (a chmod, an extended attribute) also counts, at the cost of one restart. Whole seconds, as `ps` gives a start: a Caddy that setup started in the second of its install is not older.
package func installedProgram(prefix: String, _ formula: String, _ program: String) -> (path: String, at: Date)? {
    guard let keg = realpath("\(prefix)/opt/\(formula)") else { return nil }
    let path = "\(keg)/\(program)"
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    let changed = info.st_ctimespec
    return (path, Date(timeIntervalSince1970: Double(changed.tv_sec)))
}

/// The service `brew services` runs for Caddy: pid is nil while it does not run.
package struct BrewService {
    package let pid: Int?
    package let log: String?
    package let loaded: Bool
}

/// nil when brew gives no answer.
package func caddyBrewService(_ env: [String: String]) -> BrewService? {
    let brew = ProgramCall("brew", ["services", "info", "caddy", "--json"], env: env, seconds: TimeLimit.slow).runNow()
    guard brew.status == 0,
          let list = try? JSONSerialization.jsonObject(with: Data(brew.out.utf8)) as? [[String: Any]],
          let first = list.first else { return nil }
    return BrewService(
        pid: (first["pid"] as? NSNumber)?.intValue,
        log: first["log_path"] as? String,
        loaded: first["loaded"] as? Bool == true,
    )
}
