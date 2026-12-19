// The scratch machine's parts for the tests of the setup's dnsmasq, CA, and Tailscale secret steps: a sudo that runs its script, Tailscale and dig as the run changes them, devsite's dnsmasq files, and devsite.app's `store-secret`.
@testable import DevsiteDaemons
import DevsiteMachine
@testable import DevsiteSetup
import DevsiteSteps
import Foundation

let tailscaleIp = "100.90.1.2"
let oldTailscaleIp = "100.90.9.9"
let otherTailscaleIp = "100.90.7.7"
let testSecret = "tskey-client-k123CNTRL-abcdef0123456789"

/// What Tailscale, dig, launchd, and macOS's resolver answer. dig and digAfter: what answers .internal on the Tailscale IP before the sudo call and after it, an address or a status, nil for no reply. route: the nameservers of the `internal` route, nil when `tailscale dns status` fails. loaded: launchd holds devsite's dnsmasq.
struct DnsNet {
    var backend = "Running"
    var route: [String]? = [tailscaleIp]
    var dig: String? = tailscaleIp
    var digAfter: String?
    var resolver: String? = tailscaleIp
    var loaded = true
    var devices = ""
}

extension Machine {
    var dnsmasqConf: String {
        "\(systemRoot)/Library/Application Support/devsite/dnsmasq.conf"
    }

    var dnsmasqWatcher: String {
        "\(systemRoot)/Library/Application Support/devsite/dnsmasq-watcher.zsh"
    }

    var dnsmasqPlist: String {
        "\(systemRoot)/Library/LaunchDaemons/ai.den.devsite.dnsmasq.plist"
    }

    var dnsmasqBinary: String {
        "\(prefix)/opt/dnsmasq/sbin/dnsmasq"
    }

    /// The file a stand-in sudo touches before it runs its script.
    var sudoRan: String {
        "\(dir)/sudo-ran"
    }

    /// sudo runs its `sh -c` script with no password, so a test sees each root step's command run; `install` copies as `install -o root` would.
    func sudoRunsScript() {
        // /bin after the stand-ins, for the `sh -c` a root step runs.
        fake("sudo", """
        export PATH="$PATH:/bin"
        /usr/bin/touch '\(sudoRan)'
        printf '%s' "$5" > '\(dir)/sudo-script'
        shift 3
        exec /bin/sh "$@"
        """)
        fake("install", """
        if [ "$1" = -d ]; then /bin/mkdir -p "$4"; else /bin/cp "$7" "$8"; fi
        """)
    }

    /// Homebrew's dnsmasq formula is installed.
    func dnsmasqInstalled() {
        write("", to: dnsmasqBinary)
    }

    /// devsite's dnsmasq files as the setup writes them for `ip`.
    func dnsmasqFiles(_ ip: String) {
        dnsmasqFiles(ip, binary: dnsmasqBinary, watcher: true)
    }

    /// As above; binary: the dnsmasq the LaunchDaemon names; watcher: false leaves the watcher file out.
    func dnsmasqFiles(_ ip: String, binary: String, watcher: Bool) {
        write(renderDnsmasqConf(ip), to: dnsmasqConf)
        if watcher {
            write(renderDnsmasqWatcher(), to: dnsmasqWatcher)
        }
        write(
            dnsmasqDaemon.renderPlist(watcher: dnsmasqWatcher, args: [binary, dnsmasqConf, socketfilterfw]),
            to: dnsmasqPlist,
        )
    }

    /// `brew --prefix`, `brew services info` for a Caddy that runs under `brew services`, and `brew install`, which makes the formula's binary.
    func brewInstalls() {
        let caddy: [String: Any] = [
            "name": "caddy", "pid": 701, "loaded": true, "log_path": "\(prefix)/var/log/caddy.log",
        ]
        let service = json([caddy])
        fake("brew", """
        case "$1" in
        --prefix) echo '/opt/homebrew' ;;
        services) [ "$2" = info ] && echo '\(service)'; true ;;
        install) /bin/mkdir -p '\(prefix)/opt/'"$2"'/sbin' && /usr/bin/touch '\(prefix)/opt/'"$2"'/sbin/'"$2" ;;
        esac
        """)
    }

    func tailnet(_ net: DnsNet) {
        let status = json(["BackendState": net.backend, "Self": ["TailscaleIPs": [tailscaleIp, "fd7a::1"]]])
        let dns = net.route.map { route in
            let lines = ["Split DNS Routes:"] + route.map { "  - internal                       -> \($0)" }
                + ["  - ts.net.                        -> 199.247.155.53", "", "Search Domains:"]
            return "/bin/cat <<'DNS'\n\(lines.joined(separator: "\n"))\nDNS"
        } ?? "exit 1"
        fake("tailscale", """
        case "$1 $2" in
        "status --json") echo '\(status)' ;;
        "dns status") \(dns)
          ;;
        "status ") printf '\(net.devices)' ;;
        esac
        """)
        fake("dig", """
        answer=\(shellQuote(net.dig ?? ""))
        [ -e '\(sudoRan)' ] && \(net.digAfter == nil ? ":" : "answer=\(shellQuote(net.digAfter ?? ""))")
        [ -z "$answer" ] && { echo ';; connection timed out; no servers could be reached'; exit 9; }
        case $answer in
        [0-9]*) echo ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1'
          printf 'devsite-check.internal.\\t0\\tIN\\tA\\t%s\\n' "$answer" ;;
        *) echo ";; ->>HEADER<<- opcode: QUERY, status: $answer, id: 1" ;;
        esac
        """)
        fake("dscacheutil", net.resolver.map { "printf 'name: x\\nip_address: \($0)\\n\\n'" } ?? "exit 0")
        let loaded = "\(dir)/dnsmasq-loaded"
        if net.loaded {
            write("", to: loaded)
        }
        fake("launchctl", """
        case "$1" in
        print) [ -e '\(loaded)' ] || exit 113 ;;
        bootstrap) /usr/bin/touch '\(loaded)' ;;
        bootout) /bin/rm -f '\(loaded)' ;;
        esac
        """)
    }

    /// The script of the one sudo call, as the stand-in sudo saved it; empty with no sudo call in the run.
    func sudoScripts(_ result: Run) -> [String] {
        guard result.programs.contains("sudo") else { return [] }
        return readText("\(dir)/sudo-script").map { [$0] } ?? []
    }

    /// The file devsite.app's stand-in `store-secret` writes the secret it reads from stdin to.
    var storedSecret: String {
        "\(dir)/stored-secret"
    }

    /// devsite.app's `store-secret` stores what it reads from stdin, and the login Keychain then shows devsite.app's comment. locked: it first answers that the login Keychain is locked, until `security unlock-keychain` runs. fails: it fails.
    func keychain(_ state: StandInKeychain) {
        let unlocked = "\(dir)/keychain-unlocked"
        let oldItem = "\(dir)/old-secret"
        if state.old {
            write(testSecret, to: oldItem)
        } else if state.secret {
            write(testSecret, to: storedSecret)
        }
        // The node's program is what devsite.app's executable links to.
        write("""
        #!/bin/sh
        printf '%s\\n' "store-secret $*" >> '\(callLog)'
        \(state.fails ? "exit 1" : "")
        \(state.locked ? "[ -e '\(unlocked)' ] || exit 3" : "")
        [ -e '\(oldItem)' ] && exit 1
        /bin/cat > '\(storedSecret)'
        """, to: nodeProgram)
        chmod(nodeProgram, 0o755)
        fake("security", """
        case "$1" in
        find-generic-password)
          if [ -s '\(storedSecret)' ]; then
            [ "$6" = -w ] && { /bin/cat '\(storedSecret)'; exit 0; }
            echo '    "icmt"<blob>="Only devsite.app reads this secret with no prompt."'
          elif [ -e '\(oldItem)' ]; then
            [ "$6" = -w ] && { echo '\(testSecret)'; exit 0; }
            echo '    "svce"<blob>="devsite"'
          else
            exit 44
          fi ;;
        delete-generic-password) /bin/rm -f '\(storedSecret)' '\(oldItem)' ;;
        unlock-keychain)
          [ "$(/bin/ps -o pgid= -p $$)" = "$(/bin/ps -o pgid= -p $PPID)" ] && group=shared || group=own
          printf '%s\\n' "unlock-keychain group $group" >> '\(callLog)'
          \(state.stayLocked ? ":" : "/usr/bin/touch '\(unlocked)'") ;;
        -i) /bin/cat > /dev/null ;;
        esac
        """)
    }
}

/// The login Keychain and devsite.app's `store-secret`: secret, the Keychain holds a secret devsite.app stored; old, one stored before #180, which `store-secret` may not replace; locked, `store-secret` first answers that the Keychain is locked; fails, `store-secret` fails.
struct StandInKeychain {
    var secret = false
    var old = false
    var locked = false
    var fails = false
    /// `security unlock-keychain` leaves the Keychain locked, as a wrong password does.
    var stayLocked = false
}

extension Machine {
    /// Homebrew's stand-in leaves PATH and sits at `path` under the scratch system root, where a session with no login shell (SSH) still finds it.
    func moveBrew(to path: String) {
        let target = "\(systemRoot)\(path)"
        try? FileManager.default.createDirectory(
            atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
        )
        try? FileManager.default.moveItem(atPath: "\(bin)/brew", toPath: target)
    }
}

/// Homebrew's dnsmasq 2.93 under prefix: the binary at its Cellar path, a copy of `program` or an empty file, and the opt link devsite names; real is the Cellar path with symlinks resolved, as the firewall keys it.
func homebrewDnsmasq(prefix: String, program: String?) throws -> (link: String, real: String) {
    let fileManager = FileManager.default
    let cellar = "\(prefix)/Cellar/dnsmasq/2.93/sbin"
    let link = "\(prefix)/opt/dnsmasq/sbin/dnsmasq"
    try fileManager.createDirectory(atPath: cellar, withIntermediateDirectories: true)
    try fileManager.createDirectory(
        atPath: (link as NSString).deletingLastPathComponent,
        withIntermediateDirectories: true,
    )
    if let program {
        try fileManager.copyItem(atPath: program, toPath: "\(cellar)/dnsmasq")
    } else {
        write("", to: "\(cellar)/dnsmasq")
    }
    try fileManager.createSymbolicLink(atPath: link, withDestinationPath: "\(cellar)/dnsmasq")
    return (link, resolvedPath("\(cellar)/dnsmasq"))
}

extension Machine {
    /// The macOS firewall's CLI under the scratch system root.
    var socketfilterfw: String {
        "\(systemRoot)/usr/libexec/ApplicationFirewall/socketfilterfw"
    }

    /// A `--listapps` entry, escaped for printf, that allows the running Caddy, for a test of another program's firewall entry.
    var caddyAllowedEntry: String {
        "9 : \(resolvedPath("\(prefix)/opt/caddy/bin/caddy")) \\n\\t(Allow incoming connections)\\n"
    }
}

extension Machine {
    var caddyFirewallWatcher: String {
        "\(systemRoot)/Library/Application Support/devsite/caddy-firewall.zsh"
    }

    var caddyFirewallPlist: String {
        "\(systemRoot)/Library/LaunchDaemons/ai.den.devsite.caddy-firewall.plist"
    }

    /// devsite's Caddy firewall watcher as the setup writes it, for a test of another check with the firewall on.
    func caddyFirewallWatcherFiles() {
        write(renderCaddyFirewallWatcher(), to: caddyFirewallWatcher)
        write(
            caddyFirewallDaemon.renderPlist(watcher: caddyFirewallWatcher, args: [prefix, socketfilterfw]),
            to: caddyFirewallPlist,
        )
    }
}

extension Machine {
    /// The entries of the stand-in macOS firewall, one `<path>\t<Allow or Block>` per line.
    var firewallList: String {
        "\(dir)/firewall-list"
    }

    /// While this file is there, the stand-in firewall's `--remove` fails.
    var firewallRemoveFails: String {
        "\(dir)/firewall-remove-fails"
    }

    /// A macOS firewall that is on and lists `entries`, each a path and Allow or Block; `--add` lists a path as blocked, `--unblockapp` allows a listed one, and `--remove` drops one. `--getappblocked` names a program as blocked until the list allows it, as for a node no other machine reaches.
    func firewall(_ entries: [(String, String)]) {
        write(entries.map { "\($0.0)\t\($0.1)\n" }.joined(), to: firewallList)
        fake("/usr/libexec/ApplicationFirewall/socketfilterfw", """
        list='\(firewallList)'
        edit() {
          /usr/bin/awk -F '\\t' -v OFS='\\t' -v p="$2" "$1" "$list" > "$list.new" &&
            /bin/mv "$list.new" "$list"
        }
        case "$1" in
        --getglobalstate) echo 'Firewall is enabled. (State = 1)' ;;
        --listapps)
          i=0
          while IFS="$(printf '\\t')" read -r path state; do
            i=$((i + 1))
            printf '%s : %s \\n\\t(%s incoming connections)\\n' "$i" "$path" "$state"
          done < "$list" ;;
        --getappblocked)
          allowed=$(/usr/bin/awk -F '\\t' -v p="$2" '$1 == p && $2 == "Allow"' "$list")
          [ -n "$allowed" ] || echo "Incoming connection to $2 is blocked " ;;
        --add) printf '%s\\tBlock\\n' "$2" >> "$list" ;;
        --unblockapp) edit '$1 == p { $2 = "Allow" } 1' "$2" ;;
        --remove) [ -e '\(firewallRemoveFails)' ] && exit 1; edit '$1 != p' "$2" ;;
        esac
        """)
    }
}
