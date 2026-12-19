// The repair of Homebrew's Caddy after a `brew upgrade` (#250, ADR 0009): the upgrade leaves the old process running, and the macOS firewall drops other machines' connections to a program it does not list as allowed, or whose file is gone. The node keeps the watch on Homebrew's directory and runs this.
import DevsiteMachine
import Foundation

/// caddy.run manual hands every action on the Caddy process to the user (ADR 0004). A settings file devsite cannot use stops the setup, so the node acts on nothing it may say.
private func caddyIsTheUsers(_ env: [String: String]) -> Bool {
    switch readSettings(env) {
    case let .success(settings):
        return settings.caddyRunManual
    case let .failure(error):
        logError("\(error.message); the node changes nothing of Caddy's until the file is fixed")
        return true
    }
}

/// Lets the installed Caddy through the firewall, then restarts a Caddy that started before Homebrew installed it. Only Homebrew's Caddy that `brew services` runs as this user gets the restart; a root one, or one of another installer, is the user's to restart (`devsite doctor` names it). askWatcher: wakes devsite's Caddy firewall watcher, as a change to the firewall's list needs root.
package func repairUpgradedCaddy(
    _ env: [String: String], prefix: String, _ processes: [ListedProcess], askWatcher: () -> Void,
) {
    guard let installed = installedProgram(prefix: prefix, "caddy", "bin/caddy"), !caddyIsTheUsers(env) else { return }
    let program = installed.path
    let firewall = Firewall(env: env)
    if firewall.isOn, !firewall.allows(program) {
        logError("the macOS firewall does not let \(program) through; devsite's Caddy firewall watcher adds it")
        askWatcher()
        if !waitUntilAllowed(program, firewall, env) {
            logError("the macOS firewall still does not let \(program) through; run `devsite doctor`")
        }
    }
    guard let caddy = processes.first(where: { isHomebrewCaddy($0, prefix: prefix) }),
          caddy.started < installed.at, caddy.user == NSUserName(),
          caddyBrewService(env)?.pid == caddy.pid else { return }
    logError("Caddy (pid \(caddy.pid)) started before Homebrew installed \(program); restarting it")
    let restart = ProgramCall("brew", ["services", "restart", "caddy"], env: env, seconds: TimeLimit.slow).runNow()
    if restart.succeeded == nil {
        logError("`brew services restart caddy` failed; run `devsite doctor`")
    }
}

private func isHomebrewCaddy(_ process: ListedProcess, prefix: String) -> Bool {
    let words = process.args.split(separator: " ")
    let links = ["\(prefix)/opt/caddy/bin/caddy", "\(prefix)/bin/caddy"]
    return words.count > 1 && words[1] == "run"
        && (links.contains(process.program) || process.program.hasPrefix("\(prefix)/Cellar/caddy/"))
}

private func waitUntilAllowed(_ program: String, _ firewall: Firewall, _ env: [String: String]) -> Bool {
    let deadline = Date().addingTimeInterval(env.devsite.firewallWait ?? 10)
    while Date() < deadline {
        if firewall.allows(program) {
            return true
        }
        Thread.sleep(forTimeInterval: 0.25)
    }
    return firewall.allows(program)
}

private extension Firewall {
    func allows(_ program: String) -> Bool {
        list.contains { $0.path == program && $0.allowed }
    }
}
