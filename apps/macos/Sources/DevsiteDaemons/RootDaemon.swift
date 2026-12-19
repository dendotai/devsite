// What devsite's two root LaunchDaemons share: each runs a zsh watcher, and this file holds the LaunchDaemon's plist, the comparison of the installed files with the ones this devsite writes, the root commands that write, load, and unload it, its removal, and the notification that wakes its watcher.
import DevsiteMachine
import DevsiteSteps
import Foundation

/// title names its two files in a check and a plan, and job the thing it runs.
struct RootDaemon {
    let label: String
    let title: String
    let job: String
    let scriptName: String
    let script: String
}

/// Where the daemon's root-owned files are.
package struct RootDaemonPaths {
    package let watcher: String
    package let plist: String
}

/// The setup's work for one daemon: the steps, and the files they write, which the plan names and --dry-run diffs.
package struct DaemonPlan {
    package let steps: [Step]
    package let changes: [FileChange]
}

/// launchctl bootout returns before launchd has removed the job, and a bootstrap right after fails with "5: Input/output error", so the shell waits until the job is gone.
private let unloadTries = 50

extension RootDaemon {
    func paths(_ env: [String: String]) -> RootDaemonPaths {
        RootDaemonPaths(
            watcher: "\(rootFilesDir(env))/\(scriptName)",
            plist: systemPath(env, ["Library", "LaunchDaemons", "\(label).plist"]),
        )
    }

    var filesLabel: String {
        "\(title) watcher and LaunchDaemon are up to date"
    }

    /// args: what the watcher gets after its own path. KeepAlive starts the watcher again only after a non-zero exit, which it gives when the program it listens to ends; a SIGTERM exits 0, so a bootout stays stopped. launchd waits at least 10 s between starts.
    func renderPlist(watcher: String, args: [String]) -> String {
        let strings = (["/bin/zsh", "-f", watcher] + args).map { "\t\t<string>\(xmlEscaped($0))</string>" }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key>
        \t<string>\(label)</string>
        \t<key>ProgramArguments</key>
        \t<array>
        \(strings.joined(separator: "\n"))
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

    /// Wakes the watcher with a notify(3) notification, whose name is the daemon's label: any user's notification reaches a root process (ADR 0009).
    func notify(_ env: [String: String]) {
        _ = ProgramCall(
            systemPath(env, ["usr", "bin", "notifyutil"]), ["-p", label], env: env, seconds: TimeLimit.read,
        ).runNow()
    }

    private var unloadCommands: [RootCommand] {
        let script = """
        i=0; while launchctl print system/\(label) >/dev/null 2>&1; do i=$((i+1)); \
        [ $i -ge \(unloadTries) ] && exit 1; sleep 0.1; done
        """
        return [
            RootCommand(["launchctl", "bootout", "system/\(label)"]),
            RootCommand(["sh", "-c", script], shown: "wait up to \(unloadTries / 10) s until launchd drops \(job)"),
        ]
    }

    /// `launchctl print` reads the system domain without root: exit 0 loaded, 113 not.
    private func isLoaded(_ context: Context) -> Bool {
        context.exec("launchctl", ["print", "system/\(label)"], seconds: TimeLimit.read).status == 0
    }

    /// The daemon's files that differ from what this devsite writes. They sit outside the Caddy directory, so their diff labels are absolute paths.
    func changes(_ env: [String: String], args: [String]) -> [FileChange] {
        let paths = paths(env)
        return [
            rootFileChange(paths.watcher, "\(title) watcher", script),
            rootFileChange(paths.plist, "\(title) LaunchDaemon", renderPlist(watcher: paths.watcher, args: args)),
        ].compactMap(\.self)
    }

    /// A devsite update can change the watcher or the LaunchDaemon, and the installed copies change only when the setup's step runs, as a red check here makes an update start it. old: the files that differ, at least one of them written.
    func filesCheck(_ id: CheckId, old: [String]) -> Check {
        guard !old.isEmpty else { return .green(id, filesLabel) }
        let detail = "\(old.joined(separator: " and ")) \(old.count == 1 ? "is" : "are") "
            + (old.allSatisfy(exists) ? "from another devsite version" : "missing or from another devsite version")
        return .red(id, filesLabel, detail, fix: initFix, hasStep: true)
    }

    /// Writes the files in `changes` root-owned, then loads the LaunchDaemon, or restarts the watcher so it reads them; a changed LaunchDaemon is unloaded first. launchd runs the watcher as root, so a file the user could write would let any process of the user's run code as root.
    func runCommands(_ context: Context, _ changes: [FileChange], _ temps: TempFiles) -> [RootCommand] {
        let plist = paths(context.env).plist
        let owner = ["-m", "644", "-o", "root", "-g", "wheel"]
        let writes = changes.isEmpty ? [] : [makeRootFilesDir(context.env)]
            + changes.map { RootCommand(["install"] + owner + [temps.write($0.next), $0.abs]) }
        let loaded = isLoaded(context)
        let plistChanged = changes.contains { $0.abs == plist }
        if loaded, !plistChanged {
            return writes + [RootCommand(["launchctl", "kickstart", "-k", "system/\(label)"])]
        }
        return writes + (loaded ? unloadCommands : [])
            + [RootCommand(["launchctl", "bootstrap", "system", plist])]
    }

    /// Stops the daemon and deletes its files, for `uninstall`; nil when none of them is left. The record of the firewall entries its watcher added stays, for their removal. otherFiles: what it holds beside the files every daemon has.
    func removal(_ context: Context, otherFiles: [String]) -> RootRemoval? {
        let paths = paths(context.env)
        let files = ([paths.plist, paths.watcher] + otherFiles).filter(exists)
        let loaded = isLoaded(context)
        guard loaded || !files.isEmpty else { return nil }
        return RootRemoval(
            text: "stop \(job) and remove its LaunchDaemon and root files", files: files,
            commands: (loaded ? unloadCommands : [])
                + (files.isEmpty ? [] : [RootCommand(["rm", "-f"] + files)]),
        )
    }
}

/// The zsh function both watchers let a program through the macOS firewall with. The firewall keys an entry on the program's resolved path, which a `brew upgrade` changes, and `--unblockapp` alone adds no entry (#252, #250); a path goes to the watcher's record, for `uninstall`, before it is added, so no entry lacks a record. The script sets fw, socketfilterfw's path, and added, the record.
let letThroughFirewallLines = #"""
# let_through_firewall <formula> <program>: allows the program, when one is given,
# and removes the entries of the formula's Cellar paths that no longer exist.
let_through_firewall() {
  setopt localoptions extendedglob
  local formula=$1 real=$2 listed= line entry
  for line in "${(@f)$($fw --listapps)}"; do
    [[ $line == <->' : '* ]] || continue
    entry=${${line#*' : '}%%[[:space:]]#}
    [[ -n $real && $entry == $real ]] && listed=1
    [[ $entry == */Cellar/$formula/* && ! -e $entry ]] && $fw --remove $entry >/dev/null
  done
  [[ -z $real ]] && return 0
  [[ -z $listed ]] && { print -r -- $real >> $added; $fw --add $real >/dev/null }
  $fw --unblockapp $real >/dev/null
}

"""#

/// nil when the file holds `text` already.
func rootFileChange(_ path: String, _ what: String, _ text: String) -> FileChange? {
    readText(path) == text ? nil : FileChange(rel: path, abs: path, next: text, generated: what)
}

private func xmlEscaped(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
}

package extension Context {
    /// The lines `doctor` prints above the checks: the root files of both daemons and the records of the firewall entries devsite added.
    func describeRootDaemons() -> [String] {
        let (dnsmasq, caddyFirewall) = (dnsmasqPaths, caddyFirewallPaths)
        let files = [dnsmasqConf(env), dnsmasq.watcher, caddyFirewall.watcher]
            + FirewallRecord.allCases.map { $0.path(env) }
        return [
            "devsite's root files: \(files.map(pathOrNotWritten).joined(separator: ", "))",
            "devsite's dnsmasq LaunchDaemon: \(pathOrNotWritten(dnsmasq.plist))",
            "devsite's Caddy firewall LaunchDaemon: \(pathOrNotWritten(caddyFirewall.plist))",
        ]
    }
}
