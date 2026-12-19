// The scratch machine for `devsite uninstall`'s tests: devsite's own files as the setup leaves them, a node that devsite.app's unregister stops, stand-ins for launchd, the Keychain, Homebrew, sudo, and Caddy, and a stand-in of Tailscale's split DNS API that keeps the route between requests.
import DevsiteMachine
@testable import DevsiteSetup
import Foundation

let caddyQuestion = "Remove devsite's part of your Caddy config? [Y/n]"
let routeQuestion = "Delete the internal split DNS route from your tailnet? [Y/n]"
let trustQuestion = "Stop trusting Caddy's local CA on this machine? [y/N]"
let removeQuestion = "Remove devsite from this machine?"
let ownFilesRemoved = "devsite's own files are removed from this machine."
let brewQuestions = [
    "Stop Caddy's Homebrew service (brew services stop caddy)? [y/N]",
    "Uninstall Caddy (brew uninstall caddy)? [y/N]",
    "Uninstall dnsmasq (brew uninstall dnsmasq)? [y/N]",
]

func appendLine(_ line: String, to file: String) {
    let data = Data("\(line)\n".utf8)
    if let handle = FileHandle(forWritingAtPath: file) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        FileManager.default.createFile(atPath: file, contents: data)
    }
}

/// Tailscale's split DNS API: an OAuth token for any secret, then the `internal` route, which a PATCH of null deletes. down: every request fails. Each call on the route goes to the call log as `tailscale-api <method> <path>`, so a test sees its order among the programs' calls.
final class TailnetApi: @unchecked Sendable {
    private let lock = NSLock()
    private var route: [String]?
    private var down = false
    private var reads = 0
    private var clears = 0
    private let callLog: String

    init(route: [String]?, callLog: String) {
        self.route = route
        self.callLog = callLog
    }

    var currentRoute: [String]? {
        lock.withLock { route }
    }

    var readCount: Int {
        lock.withLock { reads }
    }

    var clearCount: Int {
        lock.withLock { clears }
    }

    func goDown() {
        lock.withLock { down = true }
    }

    func answer(_ method: String, _ path: String, _ body: String) -> (Int, String) {
        lock.withLock {
            if down {
                return (500, "{}")
            }
            if path == "/api/v2/oauth/token" {
                return (200, json(["access_token": "test-token", "expires_in": 3600]))
            }
            guard path == "/api/v2/tailnet/-/dns/split-dns" else { return (404, "{}") }
            appendLine("tailscale-api \(method) \(path)", to: callLog)
            if method == "PATCH" {
                if body.contains("null") {
                    route = nil
                    clears += 1
                }
            } else {
                reads += 1
            }
            return (200, json(route.map { ["internal": $0] } ?? [:]))
        }
    }
}

/// The machine uninstall runs on. node, dnsmasq (loaded by launchd or not), secret: devsite's own files and devsite.app, its dnsmasq files, and the secret in the login Keychain, as devsite.app stored it or, oldSecret, as stored before #180. caddyfile: with STORAGE for Caddy's storage. devsiteFiles: false leaves devsite.d out. installed: false leaves Homebrew's Caddy out. running: the node on the node's port. route: the split DNS route Tailscale's API holds. peers: what the node's `GET /peers` answers.
struct DevsiteParts {
    var node = true
    var dnsmasq = true
    var dnsmasqLoaded = true
    /// Keeps devsite's Caddy firewall watcher files, which the scratch machine writes; false removes them.
    var caddyFirewall = false
    var secret = true
    var oldSecret = false
    var caddyfile = setUpCaddyfile
    var devsiteFiles = true
    var installed = true
    var running = RunningNode.stopsOnUnregister
    var route: [String]?
    var peers: [[String: Any]] = []
}

/// The node that answers on the node's port: one devsite.app's unregister stops, one of another process that holds the port, or none.
enum RunningNode {
    case stopsOnUnregister
    case holdsPort
    case none
}

final class UninstallMachine {
    let machine: Machine
    let api: TailnetApi
    private var servers: [HttpStandIn] = []

    convenience init() throws {
        try self.init(DevsiteParts())
    }

    init(_ parts: DevsiteParts) throws {
        machine = Machine(caddyfile: parts.caddyfile)
        api = TailnetApi(route: parts.route, callLog: machine.callLog)
        let fileManager = FileManager.default
        if !parts.devsiteFiles {
            try? fileManager.removeItem(atPath: machine.devsiteDir)
        }
        if !parts.installed {
            try? fileManager.removeItem(atPath: "\(machine.prefix)/opt/caddy")
            try? fileManager.removeItem(atPath: "\(machine.prefix)/bin/caddy")
        }
        if parts.node {
            // A machine moved off devsite 2.0's LaunchAgent before the setup ran again keeps its old files too.
            for file in [supportDir + "/node/cli.js", launchAgentPlist, nodeLog] {
                write("", to: file)
            }
            write("{}", to: "\(supportDir)/state.json")
            write("{}", to: "\(supportDir)/config.json")
        } else {
            machine.removeApp()
        }
        if !parts.caddyFirewall {
            try? fileManager.removeItem(atPath: machine.caddyFirewallWatcher)
            try? fileManager.removeItem(atPath: machine.caddyFirewallPlist)
            // The directory the setup writes only for devsite's root files.
            rmdir((machine.caddyFirewallWatcher as NSString).deletingLastPathComponent)
        }
        if parts.dnsmasq {
            machine.dnsmasqFiles(tailscaleIp)
            if parts.dnsmasqLoaded {
                write("", to: dnsmasqLoaded)
            }
        }
        if parts.secret {
            write(testSecret, to: parts.oldSecret ? oldSecret : storedSecret)
        }
        fakePrograms()
        let tailnet = api
        let apiServer = try HttpStandIn(answersWhile: nil, log: nil) { tailnet.answer($0, $1, $2) }
        servers.append(apiServer)
        machine.env["DEVSITE_TAILSCALE_API"] = apiServer.url
        machine.env["DEVSITE_SECURITY"] = "\(machine.bin)/keychain"
        machine.env["DEVSITE_NODE_WAIT_MS"] = parts.running == .holdsPort ? "300" : "2000"
        if parts.running != .none {
            try machine.nodeAnswers(
                projects: ["web": [:]], status: [:], peers: parts.peers, extra: [:],
                whileUp: parts.running == .stopsOnUnregister,
            )
            write("", to: machine.nodeUp)
        }
    }

    var supportDir: String {
        "\(machine.home)/Library/Application Support/devsite"
    }

    var logDir: String {
        "\(machine.home)/Library/Logs/devsite"
    }

    var nodeLog: String {
        "\(logDir)/node.log"
    }

    var launchAgentPlist: String {
        "\(machine.home)/Library/LaunchAgents/ai.den.devsite.node.plist"
    }

    var appPath: String {
        "\(machine.systemRoot)/Applications/devsite.app"
    }

    private var dnsmasqLoaded: String {
        "\(machine.dir)/dnsmasq-loaded"
    }

    private var storedSecret: String {
        "\(machine.dir)/stored-secret"
    }

    private var oldSecret: String {
        "\(machine.dir)/old-secret"
    }

    private var trustedFile: String {
        "\(machine.dir)/trusted"
    }

    private var brewServiceFile: String {
        "\(machine.dir)/brew-service-loaded"
    }

    /// The PATH sudo got from the program.
    var sudoPathFile: String {
        "\(machine.dir)/sudo-path"
    }

    private var sudoScriptsFile: String {
        "\(machine.dir)/sudo-scripts"
    }

    private var sudoRunsNothing: String {
        "\(machine.dir)/sudo-runs-nothing"
    }

    /// The login Keychain still holds the secret, either way it was stored.
    var secretKept: Bool {
        FileManager.default.fileExists(atPath: storedSecret) || FileManager.default.fileExists(atPath: oldSecret)
    }

    /// The node of `.stopsOnUnregister` still answers.
    var nodeRuns: Bool {
        FileManager.default.fileExists(atPath: machine.nodeUp)
    }

    var caddyfileText: String {
        readText(machine.caddyfile) ?? ""
    }

    /// launchd, the login Keychain, devsite.app's read of the secret, Homebrew, sudo, Caddy, and `open` with the app's launcher, as the run changes them.
    private func fakePrograms() {
        machine.fake("launchctl", """
        case "$1 $2" in
        "print system/ai.den.devsite.dnsmasq") [ -e '\(dnsmasqLoaded)' ] || exit 113 ;;
        "print system/"*) exit 113 ;;
        "bootout system/ai.den.devsite.dnsmasq") /bin/rm -f '\(dnsmasqLoaded)' ;;
        esac
        """)
        machine.fake("open", """
        case "$*" in
        *'--args unregister') /bin/rm -f '\(machine.nodeUp)' ;;
        esac
        """)
        machine.fake("security", """
        case "$1" in
        find-generic-password)
          if [ -e '\(storedSecret)' ]; then
            [ "$6" = -w ] && { /bin/cat '\(storedSecret)'; exit 0; }
            echo '    "icmt"<blob>="Only devsite.app reads this secret with no prompt."'
          elif [ -e '\(oldSecret)' ]; then
            [ "$6" = -w ] && { /bin/cat '\(oldSecret)'; exit 0; }
            echo '    "svce"<blob>="devsite"'
          else
            exit 44
          fi ;;
        delete-generic-password) /bin/rm -f '\(storedSecret)' '\(oldSecret)' ;;
        verify-cert) [ -e '\(trustedFile)' ] || exit 1 ;;
        esac
        """)
        // devsite.app's own read of the secret it stored, which DEVSITE_SECURITY points the read at.
        machine.fake("keychain", "[ -s '\(storedSecret)' ] || exit 44\n/bin/cat '\(storedSecret)'")
        fakeBrew()
        // Each script goes to sudoScripts; the script runs, with /bin after the stand-ins, unless sudoRunsNothing.
        machine.fake("sudo", """
        printf '%s\\0' "$5" >> '\(sudoScriptsFile)'
        printf '%s' "$PATH" > '\(sudoPathFile)'
        [ -e '\(sudoRunsNothing)' ] && exit 0
        export PATH="$PATH:/bin"
        shift 3
        exec /bin/sh "$@"
        """)
        machine.fake("caddy", "exit 0")
    }

    private func fakeBrew() {
        machine.fake("brew", """
        case "$1 $2" in
        "services info") if [ -e '\(brewServiceFile)' ]; then echo '[{"name":"caddy","loaded":true}]'; \
        else echo '[{"name":"caddy","loaded":false}]'; fi ;;
        esac
        """)
    }

    /// Homebrew's Caddy runs as `user`, with `config` as its --config; nil: with none, so its config came through the admin API.
    func caddyRuns(config: String?) {
        caddyRuns(user: "me", config: config)
    }

    func caddyRuns(user: String, config: String?) {
        let flag = config.map { " --config \($0)" } ?? ""
        machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run\(flag)", user: user)
        // caddyProcess fakes brew as it fakes ps; the service stays as the test set it.
        fakeBrew()
    }

    func caddyRuns() {
        caddyRuns(config: machine.caddyfile)
    }

    /// Caddy's admin API answers `GET /config/` with `config` and any DELETE with 200, and logs each request to machine.adminRequests.
    func adminHolds(_ config: String) throws {
        let admin = try HttpStandIn(answersWhile: nil, log: "\(machine.dir)/admin-requests.log") { method, path, _ in
            if method == "DELETE" {
                return (200, "{}")
            }
            return path == "/config/" ? (200, config) : (404, "{}")
        }
        servers.append(admin)
        machine.env["DEVSITE_CADDY_ADMIN"] = admin.url
    }

    /// `security verify-cert` finds Caddy's CA root trusted.
    func trustsCa() {
        write("", to: trustedFile)
    }

    /// Caddy's Homebrew service is loaded, and Homebrew's dnsmasq is installed.
    func withBrew() {
        write("", to: brewServiceFile)
        write("", to: machine.dnsmasqBinary)
    }

    /// sudo records its script and runs nothing, so root-owned files stay as they were.
    func sudoRecordsOnly() {
        write("", to: sudoRunsNothing)
    }

    var sudoScripts: [String] {
        (readText(sudoScriptsFile) ?? "").split(separator: "\0").map(String.init)
    }

    /// The calls to brew that change something: neither `brew --prefix` nor `brew services info`.
    func brewCalls(_ result: Run) -> [String] {
        result.calls
            .filter { $0.hasPrefix("brew ") && !$0.hasPrefix("brew --prefix") && !$0.hasPrefix("brew services info") }
    }

    /// Answers each question in turn with `answers`, then Enter to every question after them.
    func uninstall() -> Run {
        uninstall(["y", "y"])
    }

    func uninstall(_ answers: [String]) -> Run {
        let keys = (answers + Array(repeating: "\r", count: 8)).map { (prompt: "] ", keys: $0) }
        return machine.run(["uninstall"], input: Input(keys: keys))
    }

    /// Runs with no terminal to ask on.
    func uninstallWithNoTerminal() -> Run {
        machine.run(["uninstall"], input: Input())
    }
}

/// The part of the output after devsite's own files are removed.
func afterOwnFiles(_ stdout: String) -> String {
    stdout.range(of: ownFilesRemoved).map { String(stdout[$0.lowerBound...]) } ?? stdout
}

/// The text before `marker`, all of it when it is not there.
func before(_ marker: String, in text: String) -> String {
    text.range(of: marker).map { String(text[..<$0.lowerBound]) } ?? text
}

/// The text from `marker` on, empty when it is not there.
func from(_ marker: String, in text: String) -> String {
    text.range(of: marker).map { String(text[$0.lowerBound...]) } ?? ""
}

/// A machine with nothing of devsite's left: Homebrew's Caddy with an empty Caddyfile, and no node.
func bareMachine() throws -> UninstallMachine {
    try UninstallMachine(DevsiteParts(
        node: false, dnsmasq: false, secret: false, caddyfile: "", devsiteFiles: false, running: .none,
    ))
}

/// A machine with only devsite's part of the Caddy config, and no node.
func caddyConfigOnly() throws -> UninstallMachine {
    try UninstallMachine(DevsiteParts(node: false, dnsmasq: false, secret: false, running: .none))
}
