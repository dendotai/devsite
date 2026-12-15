// Keeps Homebrew's Caddy and devsite's dnsmasq reachable from other machines through a `brew upgrade` (#250, ADR 0009). An upgrade leaves the old process running, and the macOS firewall drops other machines' connections to a program it does not list as allowed, or whose file is gone. The node watches `<brew prefix>/opt` with kqueue, because Homebrew deletes and recreates `opt/<formula>` on every upgrade (`Keg#optlink`), and it looks again at its own start. Changes to the firewall's list need root, so the node posts a notify(3) notification to devsite's root LaunchDaemons, which do them.
import DevsiteDaemons
import DevsiteMachine
import Foundation
import NIOConcurrencyHelpers

/// What the node reads and runs for the repair.
struct BrewUpgrades {
    let env: [String: String]
    let prefix: String

    private var firewall: Firewall {
        Firewall(env: env)
    }

    /// The program's stdout, or nil when it fails.
    private func output(_ program: String, _ args: [String], seconds: Double) -> String? {
        ProgramCall(program, args, env: env, seconds: seconds).runNow().succeeded
    }

    private func firewallAllows(_ program: String) -> Bool {
        firewall.list.contains { $0.path == program && $0.allowed }
    }

    /// caddy.run manual hands every action on the Caddy process to the user (ADR 0004). A settings file devsite cannot use stops the setup, so the node acts on nothing it may say.
    private var caddyIsTheUsers: Bool {
        switch readSettings(env) {
        case let .success(settings):
            return settings.caddyRunManual
        case let .failure(error):
            logError("\(error.message); the node changes nothing of Caddy's until the file is fixed")
            return true
        }
    }

    /// Runs once after an upgrade, at the node's start, or after any other change in `opt`.
    func repair() {
        let processes = listedProcesses(env)
        repairCaddy(processes)
        restartUpgradedDnsmasq(env, prefix: prefix, processes)
    }

    /// Only Homebrew's Caddy that `brew services` runs as this user gets the restart; a root one, or one of another installer, is the user's to restart (`devsite doctor` names it).
    private func repairCaddy(_ processes: [ListedProcess]) {
        guard let installed = installedProgram(prefix: prefix, "caddy", "bin/caddy"), !caddyIsTheUsers else { return }
        let program = installed.path
        if firewall.isOn, !firewallAllows(program) {
            logError("the macOS firewall does not let \(program) through; devsite's Caddy firewall watcher adds it")
            notifyCaddyFirewallWatcher(env)
            if !waitUntilAllowed(program) {
                logError("the macOS firewall still does not let \(program) through; run `devsite doctor`")
            }
        }
        let homebrewCaddyPaths = ["\(prefix)/opt/caddy/bin/caddy", "\(prefix)/bin/caddy"]
        guard let caddy = processes.first(where: { process in
                  let words = process.args.split(separator: " ")
                  return words.count > 1 && words[1] == "run"
                      &&
                      (homebrewCaddyPaths.contains(process.program) || process.program
                          .hasPrefix("\(prefix)/Cellar/caddy/"))
              }), caddy.started < installed.at, caddy.user == NSUserName(),
              caddyBrewService(env)?.pid == caddy.pid else { return }
        logError("Caddy (pid \(caddy.pid)) started before Homebrew installed \(program); restarting it")
        if output("brew", ["services", "restart", "caddy"], seconds: TimeLimit.slow) == nil {
            logError("`brew services restart caddy` failed; run `devsite doctor`")
        }
    }

    private func waitUntilAllowed(_ program: String) -> Bool {
        let wait = env.devsite.firewallWait ?? 10
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if firewallAllows(program) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return firewallAllows(program)
    }
}

/// The kqueue source of the watch lives as long as the process.
private nonisolated(unsafe) let watchSources = NIOLockedValueBox<[Any]>([])

/// Starts the watch of `<brew prefix>/opt` and runs the repair once. Nothing with no Homebrew or no `opt` yet: Homebrew makes `opt` with its first formula, and the node's next start watches it.
func watchBrewUpgrades(env: [String: String]) {
    let queue = DispatchQueue(label: "devsite.brew-upgrades")
    queue.async {
        guard let prefix = brewPrefix(env) else { return }
        let upgrades = BrewUpgrades(env: env, prefix: prefix)
        let descriptor = open("\(prefix)/opt", O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: .write,
            queue: queue,
        )
        let settle = env.devsite.brewSettle ?? 3
        var pending: DispatchWorkItem?
        source.setEventHandler {
            pending?.cancel()
            let work = DispatchWorkItem { upgrades.repair() }
            pending = work
            queue.asyncAfter(deadline: .now() + settle, execute: work)
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watchSources.withLockedValue { $0.append(source) }
        upgrades.repair()
    }
}
