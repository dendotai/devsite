// devsite's Caddy firewall watcher (ADR 0009): a root LaunchDaemon that lets Homebrew's Caddy through the macOS firewall at its start and on each notification the node posts after a `brew upgrade`, as the firewall keys an entry on the Cellar path the upgrade changes (#250). The setup writes and loads it in its one sudo call, `doctor` checks its files, and `uninstall` removes it.
import Foundation

let caddyFirewallLabel = "ai.den.devsite.caddy-firewall"

/// devsite's root-owned files of the watcher; the directory is the dnsmasq files' one.
struct CaddyFirewallPaths {
    let watcher: String
    let plist: String

    /// The paths the watcher added to the macOS firewall's list, one per line, for `uninstall` to remove.
    var firewallAdded: String {
        "\((watcher as NSString).deletingLastPathComponent)/caddy-firewall-added"
    }
}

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

    allow() {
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
    allow
    while read -p -r _; do
      allow
    done
    # notifyutil ended with no SIGTERM: a non-zero exit makes launchd start the watcher again.
    exit 1

    """#
}

// swiftlint:enable line_length

/// As devsite's dnsmasq LaunchDaemon: KeepAlive starts the watcher again only after a non-zero exit.
func renderCaddyFirewallPlist(prefix: String, watcher: String, socketfilterfw: String) -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    \t<key>Label</key>
    \t<string>\(caddyFirewallLabel)</string>
    \t<key>ProgramArguments</key>
    \t<array>
    \t\t<string>/bin/zsh</string>
    \t\t<string>-f</string>
    \t\t<string>\(xmlEscaped(watcher))</string>
    \t\t<string>\(xmlEscaped(prefix))</string>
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

private let watcherLabel = "devsite's Caddy firewall watcher and LaunchDaemon are up to date"

extension Context {
    var caddyFirewallPaths: CaddyFirewallPaths {
        CaddyFirewallPaths(
            watcher: "\(dnsmasqPaths.rootDir)/caddy-firewall.zsh",
            plist: systemPath("Library", "LaunchDaemons", "\(caddyFirewallLabel).plist"),
        )
    }

    /// `launchctl print` reads the system domain without root: exit 0 loaded, 113 not.
    private var caddyFirewallLoaded: Bool {
        exec("launchctl", ["print", "system/\(caddyFirewallLabel)"]).status == 0
    }

    /// The watcher's files that differ from what this devsite writes for the Homebrew prefix. Absolute paths, as for the dnsmasq files.
    func caddyFirewallChanges(prefix: String) -> [FileChange] {
        let paths = caddyFirewallPaths
        let plist = renderCaddyFirewallPlist(prefix: prefix, watcher: paths.watcher, socketfilterfw: socketfilterfw)
        let wanted = [
            (paths.watcher, "devsite's Caddy firewall watcher", renderCaddyFirewallWatcher()),
            (paths.plist, "devsite's Caddy firewall LaunchDaemon", plist),
        ]
        return wanted.filter { readText($0.0) != $0.2 }
            .map { FileChange(rel: $0.0, abs: $0.0, next: $0.2, generated: $0.1) }
    }

    /// Only Homebrew's Caddy gets the watcher; it runs while the firewall is off too, so a firewall turned on later is covered. A devsite update can change the watcher, and the installed copies change only when the setup runs, as a red check here makes an update start it.
    func caddyFirewallWatcherCheck(_ install: KnownInstall) -> Check? {
        guard case let .homebrew(prefix) = install.kind, install.installed else { return nil }
        let paths = caddyFirewallPaths
        let written = [paths.watcher, paths.plist].filter(exists)
        guard !written.isEmpty else {
            let why = "it is not installed, so a `brew upgrade` of Caddy cuts other machines off until init runs"
            return .red(watcherLabel, why, fix: initFix, repair: .caddyFirewallWatcher)
        }
        let old = caddyFirewallChanges(prefix: prefix).map(\.abs)
        guard !old.isEmpty else { return .green(watcherLabel) }
        let detail = "\(old.joined(separator: " and ")) \(old.count == 1 ? "is" : "are") "
            +
            (old
                .allSatisfy(written.contains) ? "from another devsite version" :
                "missing or from another devsite version")
        return .red(watcherLabel, detail, fix: initFix, repair: .caddyFirewallWatcher)
    }

    /// One root step: write the files that differ, then load the LaunchDaemon, or restart the watcher so it reads a new script; a changed LaunchDaemon is unloaded first.
    func caddyFirewallWatcherSteps(_ repairs: Set<Repair>, _ install: KnownInstall?, _ temps: TempFiles)
        -> (steps: [Step], changes: [FileChange])
    {
        guard repairs.contains(.caddyFirewallWatcher), let install, case let .homebrew(prefix) = install.kind else {
            return ([], [])
        }
        let paths = caddyFirewallPaths
        let changes = caddyFirewallChanges(prefix: prefix)
        let owner = ["-m", "644", "-o", "root", "-g", "wheel"]
        let writes = changes.isEmpty ? [] : [RootCommand(["install", "-d", "-m", "755", dnsmasqPaths.rootDir])]
            + changes.map { RootCommand(["install"] + owner + [temps.write($0.next), $0.abs]) }
        let loaded = caddyFirewallLoaded
        let plistChanged = changes.contains { $0.abs == paths.plist }
        var launchd: [RootCommand] = []
        if loaded, plistChanged {
            launchd += [
                RootCommand(["launchctl", "bootout", "system/\(caddyFirewallLabel)"]),
                waitUntilUnloaded(caddyFirewallLabel, "devsite's Caddy firewall watcher"),
            ]
        }
        launchd.append(!loaded || plistChanged
            ? RootCommand(["launchctl", "bootstrap", "system", paths.plist])
            : RootCommand(["launchctl", "kickstart", "-k", "system/\(caddyFirewallLabel)"]))
        let step = Step(
            text: "run devsite's Caddy firewall watcher",
            details: [
                """
                devsite's LaunchDaemon \(paths.plist) lets Homebrew's Caddy through the macOS firewall as root, \
                at its start and each time the devsite node sees a `brew upgrade`
                """,
            ],
            repair: .caddyFirewallWatcher, action: .root(writes + launchd),
        )
        return ([step], changes)
    }

    /// The root commands that stop the watcher, remove the firewall entries it added, and delete its files, for `uninstall`; nil when none of them is left. An entry the user or the setup added stays, as the watcher records only the ones it added.
    func removeCaddyFirewallCommands() -> [RootCommand]? {
        let paths = caddyFirewallPaths
        let loaded = caddyFirewallLoaded
        let files = [paths.plist, paths.watcher, paths.firewallAdded].filter(exists)
        guard loaded || !files.isEmpty else { return nil }
        let unload = loaded ? [
            RootCommand(["launchctl", "bootout", "system/\(caddyFirewallLabel)"]),
            waitUntilUnloaded(caddyFirewallLabel, "devsite's Caddy firewall watcher"),
        ] : []
        let added = NSOrderedSet(array: (readText(paths.firewallAdded) ?? "").split(separator: "\n").map(String.init))
            .array.compactMap { $0 as? String }
        let listed = Set(firewallList().map(\.path))
        let removes = added.filter(listed.contains).map { RootCommand([socketfilterfw, "--remove", $0]) }
        return unload + removes + [RootCommand(["rm", "-f"] + [paths.plist, paths.watcher, paths.firewallAdded])]
    }
}
