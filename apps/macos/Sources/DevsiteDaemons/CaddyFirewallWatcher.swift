// devsite's Caddy firewall watcher (ADR 0009): a root LaunchDaemon that lets Homebrew's Caddy through the macOS firewall at its start and on each notification the node posts after a `brew upgrade`, as the firewall keys an entry on the Cellar path the upgrade changes (#250). The setup writes and loads it in its one sudo call, `doctor` checks its files, and `uninstall` removes it.
import DevsiteMachine
import DevsiteSteps

let caddyFirewallDaemon = RootDaemon(
    label: "ai.den.devsite.caddy-firewall", title: "devsite's Caddy firewall", job: "devsite's Caddy firewall watcher",
    scriptName: "caddy-firewall.zsh", script: renderCaddyFirewallWatcher(), record: .caddyWatcher,
)

// The script is one string, longer than a function body may be.
// swiftlint:disable line_length
/// The watcher allows only a program under `<prefix>/Cellar/caddy/`, the resolved path of `opt/caddy`, as any process of the user's can post the notification and point the link. notifyutil -R registers again after notifyd restarts. A coprocess, so the watcher reads each notification as a line and stops notifyutil when launchd stops it.
func renderCaddyFirewallWatcher() -> String {
    #"""
    #!/bin/zsh -f
    # devsite's Caddy firewall watcher (ADR 0009): lets Homebrew's Caddy through the macOS firewall. `devsite init` writes this file.
    # Usage: caddy-firewall.zsh <Homebrew prefix> <socketfilterfw>
    prefix=$1 fw=$2
    added=${0:A:h}/caddy-firewall-added
    notifier=
    trap '[[ -n $notifier ]] && kill $notifier 2>/dev/null; exit 0' TERM INT

    allow_through_firewall() {
      setopt localoptions extendedglob
      [[ $($fw --getglobalstate) == *enabled* ]] || return 0
      local real=$prefix/opt/caddy/bin/caddy listed= line entry
      real=${real:A}
      [[ $real == ${prefix:A}/Cellar/caddy/*/bin/caddy && -f $real ]] || real=
      for line in "${(@f)$($fw --listapps)}"; do
        [[ $line == <->' : '* ]] || continue
        entry=${${line#*' : '}%%[[:space:]]#}
        [[ -n $real && $entry == $real ]] && listed=1
        [[ $entry == */Cellar/caddy/* && ! -e $entry ]] && $fw --remove $entry >/dev/null
      done
      [[ -z $real ]] && return 0
      [[ -z $listed ]] && $fw --add $real >/dev/null && print -r -- $real >> $added
      $fw --unblockapp $real >/dev/null
    }

    # DEVSITE_NOTIFYUTIL is for tests.
    coproc ${DEVSITE_NOTIFYUTIL:-/usr/bin/notifyutil} -R -w ai.den.devsite.caddy-firewall
    notifier=$!
    allow_through_firewall
    while read -p -r _; do
      allow_through_firewall
    done
    # notifyutil ended with no SIGTERM: a non-zero exit makes launchd start the watcher again.
    exit 1

    """#
}

// swiftlint:enable line_length

/// Asks the watcher to let the installed Caddy through the firewall.
package func notifyCaddyFirewallWatcher(_ env: [String: String]) {
    caddyFirewallDaemon.notify(env)
}

package extension CheckId {
    static let caddyFirewallWatcher = CheckId("caddy-firewall-watcher")
}

package extension Context {
    var caddyFirewallPaths: RootDaemonPaths {
        caddyFirewallDaemon.paths(env)
    }

    private func caddyFirewallChanges(prefix: String) -> [FileChange] {
        caddyFirewallDaemon.changes(env, args: [prefix, firewall.program])
    }

    /// prefix: Homebrew's, as only its Caddy gets the watcher. The watcher runs while the firewall is off too, so a firewall turned on later is covered.
    func caddyFirewallWatcherCheck(prefix: String) -> Check {
        let paths = caddyFirewallPaths
        guard exists(paths.watcher) || exists(paths.plist) else {
            return .red(
                .caddyFirewallWatcher, caddyFirewallDaemon.filesLabel,
                "it is not installed, so a `brew upgrade` of Caddy cuts other machines off until init runs",
                fix: initFix, hasStep: true,
            )
        }
        return caddyFirewallDaemon.filesCheck(
            .caddyFirewallWatcher, old: caddyFirewallChanges(prefix: prefix).map(\.abs),
        )
    }

    func planCaddyFirewallWatcher(prefix: String, _ temps: TempFiles) -> DaemonPlan {
        let changes = caddyFirewallChanges(prefix: prefix)
        let step = Step(
            text: "run devsite's Caddy firewall watcher",
            details: [
                """
                devsite's LaunchDaemon \(caddyFirewallPaths.plist) lets Homebrew's Caddy through the macOS firewall \
                as root, at its start and each time the devsite node sees a `brew upgrade`
                """,
            ],
            fixes: [.caddyFirewallWatcher], action: .root(caddyFirewallDaemon.runCommands(self, changes, temps)),
        )
        return DaemonPlan(steps: [step], changes: changes)
    }

    func removeCaddyFirewallWatcher() -> RootRemoval? {
        caddyFirewallDaemon.removal(self, otherFiles: [])
    }
}
