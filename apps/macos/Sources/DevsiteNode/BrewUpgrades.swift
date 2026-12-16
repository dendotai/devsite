// Keeps Homebrew's Caddy and devsite's dnsmasq reachable from other machines through a `brew upgrade` (#250, ADR 0009). An upgrade leaves the old process running, and the macOS firewall drops other machines' connections to a program it does not list as allowed, or whose file is gone. The node watches `<brew prefix>/opt` with kqueue, because Homebrew deletes and recreates `opt/<formula>` on every upgrade (`Keg#optlink`), and it looks again at its own start. Changes to the firewall's list need root, so the node posts a notify(3) notification to devsite's root LaunchDaemons, which do them.
import DevsiteCaddy
import DevsiteDaemons
import DevsiteMachine
import Dispatch
import NIOConcurrencyHelpers

/// Runs once after an upgrade, at the node's start, or after any other change in `opt`.
func repairUpgrades(env: [String: String], prefix: String) {
    let processes = listedProcesses(env)
    repairUpgradedCaddy(env, prefix: prefix, processes) { notifyCaddyFirewallWatcher(env) }
    restartUpgradedDnsmasq(env, prefix: prefix, processes)
}

/// The watch of `<brew prefix>/opt`, for as long as the object lives.
final class BrewUpgradeWatch: Sendable {
    private let source = NIOLockedValueBox<(any DispatchSourceFileSystemObject)?>(nil)
    private let queue = DispatchQueue(label: "devsite.brew-upgrades")

    deinit {
        stop()
    }

    func stop() {
        source.withLockedValue { $0?.cancel() }
    }

    /// Starts the watch and runs the repair once. Nothing with no Homebrew or no `opt` yet: Homebrew makes `opt` with its first formula, and the node's next start watches it.
    func start(env: [String: String]) {
        queue.async { [queue, source] in
            guard let prefix = brewPrefix(env) else { return }
            let descriptor = open("\(prefix)/opt", O_EVTONLY)
            guard descriptor >= 0 else { return }
            let watch = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: .write,
                queue: queue,
            )
            let settle = env.devsite.brewSettle ?? 3
            var pending: DispatchWorkItem?
            watch.setEventHandler {
                pending?.cancel()
                let work = DispatchWorkItem { repairUpgrades(env: env, prefix: prefix) }
                pending = work
                queue.asyncAfter(deadline: .now() + settle, execute: work)
            }
            watch.setCancelHandler { close(descriptor) }
            watch.resume()
            source.withLockedValue { $0 = watch }
            repairUpgrades(env: env, prefix: prefix)
        }
    }
}
