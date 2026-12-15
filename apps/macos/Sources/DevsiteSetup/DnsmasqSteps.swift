// The setup's dnsmasq steps (ADR 0003): Homebrew's dnsmasq, devsite's config, watcher, and LaunchDaemon, written root-owned and loaded in the one sudo call. A dnsmasq the user runs is never changed.
import DevsiteMachine
import DevsiteSteps
import Foundation

let dnsmasqLabel = "ai.den.devsite.dnsmasq"

func renderDnsmasqConf(_ ip: String) -> String {
    """
    # devsite's dnsmasq (ADR 0003): answers .internal with this machine's Tailscale IP, on that IP only.
    # `devsite init` rewrites this file when the Tailscale IP changes.
    listen-address=\(ip)
    bind-interfaces
    no-resolv
    no-hosts
    no-poll
    pid-file=
    address=/internal/\(ip)

    """
}

// The script is one string, longer than a function body may be.
// swiftlint:disable line_length function_body_length
/// The watcher starts a dnsmasq that exited only on the next settled change, so a failing dnsmasq never loops. The macOS firewall blocks a root dnsmasq it does not list as allowed, and keys the entry on the binary's real path, which a `brew upgrade` changes; `--unblockapp` alone adds no entry (#252). So before each start the watcher adds the real path, allows it, records an added path for `uninstall`, and removes the entries of dnsmasq Cellar paths that no longer exist. A `brew upgrade` leaves the old dnsmasq running, so the node posts the notification `dnsmasqNotification` after one (ADR 0009) and the watcher restarts dnsmasq; notifyutil runs beside scutil in the coprocess, so both print to one pipe; the coprocess stops notifyutil when scutil ends, so the pipe closes, and stops both on a SIGTERM. zsh, because macOS's bash 3.2 takes no fractional read timeout. `tailscale down` removes the address from the interface, though `tailscale ip -4` still reports it, so the ifconfig test agrees with doctor's BackendState read; the reason sits here, not in the script, so a change to it does not rewrite the installed watcher.
func renderDnsmasqWatcher() -> String {
    #"""
    #!/bin/zsh -f
    # devsite's dnsmasq watcher (ADR 0003): runs dnsmasq while this machine has a Tailscale IP. `devsite init` writes this file.
    # Usage: dnsmasq-watcher.zsh <dnsmasq binary> <dnsmasq config> <socketfilterfw>
    zmodload zsh/parameter
    dnsmasq=$1 conf=$2 fw=$3
    # Seconds with no notification before the watcher acts: one change sends a burst of them. DEVSITE_WATCHER_SETTLE is for tests.
    settle=${DEVSITE_WATCHER_SETTLE:-0.5}
    child= notifier=
    trap 'stop; [[ -n $notifier ]] && kill $notifier 2>/dev/null; exit 0' TERM INT

    # Tailscale's IP is in 100.64.0.0/10; its utun interface name differs per machine.
    tailscale_up() {
      ifconfig | grep -Eq '^[[:space:]]+inet 100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.'
    }

    # zsh's job table drops dnsmasq once it exits, so a reused PID never reads as dnsmasq.
    running() { [[ -n $child && " ${(v)jobstates} " == *":$child="* ]] }

    stop() {
      running && { kill $child; wait $child }
      child=
    }

    allow_through_firewall() {
      setopt localoptions extendedglob
      local real=${dnsmasq:A} listed= line entry
      for line in "${(@f)$($fw --listapps)}"; do
        [[ $line == <->' : '* ]] || continue
        entry=${${line#*' : '}%%[[:space:]]#}
        [[ $entry == $real ]] && listed=1
        [[ $entry == */Cellar/dnsmasq/* && ! -e $entry ]] && $fw --remove $entry >/dev/null
      done
      [[ -z $listed ]] && $fw --add $real >/dev/null && print -r -- $real >> ${conf:h}/dnsmasq-firewall-added
      $fw --unblockapp $real >/dev/null
    }

    apply() {
      if tailscale_up; then
        running || { allow_through_firewall; $dnsmasq --keep-in-foreground --conf-file=$conf & child=$! }
      else
        stop
      fi
    }

    # A coprocess keeps scutil's stdin open, so it watches until the watcher stops it. DEVSITE_NOTIFYUTIL is for tests.
    coproc {
      ${DEVSITE_NOTIFYUTIL:-/usr/bin/notifyutil} -R -w ai.den.devsite.dnsmasq & n=$!
      scutil <&0 & s=$!
      trap 'kill $s $n 2>/dev/null; exit 0' TERM
      wait $s
      kill $n 2>/dev/null
    }
    notifier=$!
    print -p 'n.add State:/Network/Global/IPv4'
    print -p 'n.add State:/Network/Interface/[^/]+/IPv4 pattern'
    print -p 'n.watch'
    apply
    # A line ai.den.devsite.dnsmasq asks for a restart, after a `brew upgrade`; any other line is a network notification. The state is read after the burst ends.
    while read -p -r line; do
      restart=
      [[ $line == ai.den.devsite.dnsmasq ]] && restart=1
      while read -p -r -t $settle line; do [[ $line == ai.den.devsite.dnsmasq ]] && restart=1; done
      [[ -n $restart ]] && stop
      apply
    done
    # scutil ended with no SIGTERM: a non-zero exit makes launchd start the watcher again.
    stop
    exit 1

    """#
}

// swiftlint:enable line_length function_body_length

func xmlEscaped(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
}

/// KeepAlive starts the watcher again only after a non-zero exit, which it gives when scutil ends; a SIGTERM exits 0, so a bootout stays stopped. launchd waits at least 10 s between starts.
func renderDnsmasqPlist(binary: String, conf: String, watcher: String, socketfilterfw: String) -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    \t<key>Label</key>
    \t<string>\(dnsmasqLabel)</string>
    \t<key>ProgramArguments</key>
    \t<array>
    \t\t<string>/bin/zsh</string>
    \t\t<string>-f</string>
    \t\t<string>\(xmlEscaped(watcher))</string>
    \t\t<string>\(xmlEscaped(binary))</string>
    \t\t<string>\(xmlEscaped(conf))</string>
    \t\t<string>\(xmlEscaped(socketfilterfw))</string>
    \t</array>
    \t<key>RunAtLoad</key>
    \t<true/>
    \t<key>KeepAlive</key>
    \t<dict>
    \t\t<key>SuccessfulExit</key>
    \t\t<false/>
    \t</dict>
    </dict>
    </plist>

    """
}

/// The setup's dnsmasq work: the steps, and the files they write, which the plan names and --dry-run diffs.
struct DnsmasqPlan {
    let steps: [Step]
    let changes: [FileChange]
}

/// launchctl bootout returns before launchd has removed the job, and a bootstrap right after fails with "5: Input/output error", so the shell waits until the job is gone.
private let unloadTries = 50

/// what: the job as the plan names it.
func waitUntilUnloaded(_ label: String, _ what: String) -> RootCommand {
    let script = """
    i=0; while launchctl print system/\(label) >/dev/null 2>&1; do i=$((i+1)); \
    [ $i -ge \(unloadTries) ] && exit 1; sleep 0.1; done
    """
    return RootCommand(["sh", "-c", script], shown: "wait up to \(unloadTries / 10) s until launchd drops \(what)")
}

extension Context {
    /// `launchctl print` reads the system domain without root: exit 0 loaded, 113 not.
    private var dnsmasqLoaded: Bool {
        exec("launchctl", ["print", "system/\(dnsmasqLabel)"], seconds: TimeLimit.read).status == 0
    }

    /// devsite's files that differ from what the setup writes. They sit outside the Caddy directory, so their diff labels are absolute paths.
    func dnsmasqChanges(_ dnsmasq: Dnsmasq) -> [FileChange] {
        let paths = dnsmasq.paths
        let plist = renderDnsmasqPlist(
            binary: dnsmasq.binary ?? "dnsmasq", conf: paths.conf, watcher: paths.watcher,
            socketfilterfw: firewall.program,
        )
        let wanted = [
            (paths.conf, "devsite's dnsmasq config", renderDnsmasqConf(dnsmasq.ip)),
            (paths.watcher, "devsite's dnsmasq watcher", renderDnsmasqWatcher()),
            (paths.plist, "devsite's dnsmasq LaunchDaemon", plist),
        ]
        return wanted.filter { readText($0.0) != $0.2 }
            .map { FileChange(rel: $0.0, abs: $0.0, next: $0.2, generated: $0.1) }
    }

    /// Loads the LaunchDaemon, or restarts dnsmasq so it rereads its config; a changed LaunchDaemon is unloaded first.
    private func launchdCommands(_ paths: DnsmasqPaths, plistChanged: Bool) -> [RootCommand] {
        let loaded = dnsmasqLoaded
        var commands: [RootCommand] = []
        if loaded, plistChanged {
            commands += [
                RootCommand(["launchctl", "bootout", "system/\(dnsmasqLabel)"]),
                waitUntilUnloaded(dnsmasqLabel, "devsite's dnsmasq"),
            ]
        }
        if !loaded || plistChanged {
            commands.append(RootCommand(["launchctl", "bootstrap", "system", paths.plist]))
        } else {
            commands.append(RootCommand(["launchctl", "kickstart", "-k", "system/\(dnsmasqLabel)"]))
        }
        return commands
    }

    /// One root step: write devsite's files when they differ, then load or restart dnsmasq. dnsmasq runs as root and reads its config as root, so both files are root-owned: a config the user could write would let any process of the user's run code as root.
    func planDnsmasq(_ dnsmasq: Dnsmasq, _ temps: TempFiles) -> DnsmasqPlan {
        let paths = dnsmasq.paths
        let changes = dnsmasqChanges(dnsmasq)
        let dir = paths.rootDir
        let owner = ["-m", "644", "-o", "root", "-g", "wheel"]
        let writes = changes.isEmpty ? [] : [RootCommand(["install", "-d", "-m", "755", dir])]
            + changes.map { RootCommand(["install"] + owner + [temps.write($0.next), $0.abs]) }
        let launchd = launchdCommands(paths, plistChanged: changes.contains { $0.abs == paths.plist })
        let runs = """
        devsite's LaunchDaemon \(paths.plist) runs dnsmasq as root with \(paths.conf) while this machine has a \
        Tailscale IP: it listens on \(dnsmasq.ip) only and answers .internal with \(dnsmasq.ip)
        """
        let firewall = "before each start, it lets dnsmasq through the macOS firewall"
        var details = [runs, firewall]
        if let stale = dnsmasq.staleIp {
            details
                .append(
                    "the Tailscale IP changed from \(stale); dnsmasq rereads it only on a restart, so sudo runs again",
                )
        }
        var steps: [Step] = []
        if let formula = dnsmasq.binary, !exists(formula) {
            steps.append(Step(text: "install dnsmasq with Homebrew", fixes: [], action: .run {
                guard runInTerminal("brew", ["install", "dnsmasq"]) == 0 else {
                    throw StepFailure("`brew install dnsmasq` failed")
                }
            }))
        }
        steps.append(Step(
            text: "\(changes.isEmpty ? "restart" : "run") devsite's dnsmasq on \(dnsmasq.ip)", details: details,
            fixes: .dnsmasqRun, action: .root(writes + launchd),
        ))
        return DnsmasqPlan(steps: steps, changes: changes)
    }

    /// launchd returns before dnsmasq binds, and the checks after the run ask it.
    func waitForDnsmasq(_ ip: String) async {
        let wait = env.devsite.dnsmasqWait ?? 3
        let deadline = Date().addingTimeInterval(wait)
        while digAnswer(ip) != ip, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}

extension Context {
    /// Stops devsite's dnsmasq and deletes its files, for `uninstall`; nil when none of them is left. A dnsmasq of the user's own is never touched (ADR 0003), and a firewall entry the user had before the watcher ran stays, as the watcher records only the entries it added.
    func removeDnsmasq() -> RootRemoval? {
        let paths = dnsmasqPaths
        let loaded = dnsmasqLoaded
        let files = [paths.plist, paths.conf, paths.watcher, paths.firewallAdded].filter(exists)
        guard loaded || !files.isEmpty else { return nil }
        let unload = loaded ? [
            RootCommand(["launchctl", "bootout", "system/\(dnsmasqLabel)"]),
            waitUntilUnloaded(dnsmasqLabel, "devsite's dnsmasq"),
        ] :
            []
        return RootRemoval(
            text: "stop devsite's dnsmasq and remove its LaunchDaemon and root files", files: files,
            commands: unload + removeFirewallEntries(recordedIn: paths.firewallAdded)
                + (files.isEmpty ? [] : [RootCommand(["rm", "-f"] + files)]),
        )
    }

    /// The root commands that remove the firewall entries one of devsite's watchers recorded as its own, while the firewall still lists them.
    func removeFirewallEntries(recordedIn record: String) -> [RootCommand] {
        // The watcher adds a path again after anyone removed its entry, so the record can name it twice.
        let added = NSOrderedSet(array: (readText(record) ?? "").split(separator: "\n").map(String.init))
            .array.compactMap { $0 as? String }
        guard !added.isEmpty else { return [] }
        let listed = Set(firewall.list.map(\.path))
        return added.filter(listed.contains).map { RootCommand([firewall.program, "--remove", $0]) }
    }
}
