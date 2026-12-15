// Homebrew on this Mac: its prefix, and the service it runs for Caddy.
import Foundation

/// DEVSITE_BREW_PREFIX in place of `brew --prefix`; nil with no Homebrew on this machine.
package func brewPrefix(_ env: [String: String]) -> String? {
    if let prefix = env.devsite.brewPrefix {
        return prefix
    }
    let prefix = ProgramCall("brew", ["--prefix"], env: env, seconds: TimeLimit.slow).runNow()
    return prefix.status == 0 && !prefix.out.isEmpty ? prefix.out : nil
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
