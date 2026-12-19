// A machine as the setup and `doctor` see it, for tests that run the built `devsite` program as a process: a scratch Homebrew prefix with Caddy's files, a scratch home and system root, stand-in programs on PATH that log each call, a test CA, and HTTP stand-ins for Caddy's admin API and the devsite node.
import Foundation

let host = "web.internal"

/// The built program; `swift test` builds it, as the test target depends on it.
let devsiteProgram = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(".build/debug/devsite").path

/// The path with every link resolved; nil when it does not exist.
func realpath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A port nothing listens on, so a run with no stand-in reaches no real Caddy or node.
let closedUrl = "http://127.0.0.1:9"

func write(_ text: String, to path: String) {
    try? FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
    )
    FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
}

func json(_ value: Any) -> String {
    // swiftlint:disable:next force_try
    String(bytes: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), encoding: .utf8) ?? ""
}

/// What one run printed and which stand-in programs it called, each as `<name> <args>`.
struct Run {
    let status: Int32
    let stdout: String
    let stderr: String
    let calls: [String]

    var programs: [String] {
        calls.map { String($0.split(separator: " ")[0]) }
    }
}

/// devsite's route as Caddy holds it once it loaded devsite's route file: the LAN guard lets in 127.0.0.1, ::1, and the Tailscale range, then the route proxies to the node.
func nodeRoute() -> [String: Any] {
    nodeRoute(allowing: ["127.0.0.1", "::1", "100.64.0.0/10"])
}

/// As above, with the LAN guard letting in `ranges`.
func nodeRoute(allowing ranges: [String]) -> [String: Any] {
    let subroute: [String: Any] = [
        "handler": "subroute",
        "routes": [
            [
                "match": [["not": [["remote_ip": ["ranges": ranges]]]]],
                "handle": [["handler": "static_response", "abort": true]],
            ],
            ["handle": [["handler": "reverse_proxy", "upstreams": [["dial": "127.0.0.1:47380"]]]]],
        ],
    ]
    return [
        "match": [["host": ["*.internal", "*.localhost"]]],
        "handle": [subroute],
        "terminal": true,
    ]
}

/// The Caddyfile the setup writes on a machine with no Caddyfile and Caddy's storage at STORAGE.
let setUpCaddyfile = """
{
\t# Pin PKI storage so Caddy's local CA is the SAME no matter how Caddy runs
\t# it (the always-on service vs a foreground process). Every device trusts
\t# this one CA root: STORAGE/pki/authorities/local/root.crt
\tstorage file_system {
\t\troot "STORAGE"
\t}
\t# devsite: Caddy asks the devsite node before it signs a certificate for a name.
\ton_demand_tls {
\t\task http://127.0.0.1:47380/tls-allowed
\t}
}

import devsite.d/*.caddy # devsite

"""

/// What the stand-in `ps` shows for a Caddy that runs.
private struct StandInProcess {
    var user = "me"
    var pid = 774
    var ppid = 1
    var servicePid: Int?
    var environment = ""
}

/// One scratch machine. Each test makes its own, so tests run in parallel.
final class Machine {
    let dir: String
    let prefix: String
    let caddyfile: String
    let storage: String
    let home: String
    let systemRoot: String
    let bin: String
    let callLog: String
    var repo: String
    /// The program the stand-in node names as its runtime, which devsite.app's executable links to.
    let nodeProgram: String
    var env: [String: String] = [:]
    private var servers: [HttpStandIn] = []

    /// A machine as the setup leaves it: Homebrew's caddy in the scratch prefix, a Caddyfile that pins storage, the CA root in that storage, devsite.app signed by devsite, and a repo whose apps/web declares the name web. root: nil leaves the storage with no CA.
    convenience init() {
        self.init(root: Pki.shared.root, caddyfile: setUpCaddyfile)
    }

    convenience init(root: String?) {
        self.init(root: root, caddyfile: setUpCaddyfile)
    }

    convenience init(caddyfile text: String) {
        self.init(root: Pki.shared.root, caddyfile: text)
    }

    init(root: String?, caddyfile text: String) {
        // The real path, as the program reads its folder: the temp folder sits under a link, /var to /private/var.
        dir = (realpath(NSTemporaryDirectory()) ?? NSTemporaryDirectory()) + "/devsite-machine-\(UUID().uuidString)"
        prefix = "\(dir)/prefix"
        caddyfile = "\(prefix)/etc/Caddyfile"
        storage = "\(prefix)/etc/storage"
        home = "\(dir)/home"
        systemRoot = "\(dir)/system"
        bin = "\(dir)/bin"
        callLog = "\(dir)/calls.log"
        repo = "\(dir)/repo"
        nodeProgram = "\(dir)/node-program"
        for folder in [home, systemRoot, bin, "\(prefix)/opt/caddy/bin", "\(prefix)/bin"] {
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        write("", to: "\(prefix)/opt/caddy/bin/caddy")
        try? FileManager.default.createSymbolicLink(
            atPath: "\(prefix)/bin/caddy", withDestinationPath: "\(prefix)/opt/caddy/bin/caddy",
        )
        write(text.replacingOccurrences(of: "STORAGE", with: storage), to: caddyfile)
        writeDevsiteFiles()
        caddyFirewallWatcherFiles()
        // Also in the storage Caddy uses with no storage line (Sources/DevsiteCaddy/CaddyStorage.swift), so a machine of any install has a CA.
        if let root {
            for storageRoot in [storage, "\(prefix)/var/lib/caddy", "\(home)/Library/Application Support/Caddy"] {
                write(root, to: "\(storageRoot)/pki/authorities/local/root.crt")
            }
        }
        write(json(["name": "web", "devSite": ["name": "web"]]), to: "\(repo)/apps/web/package.json")
        write("", to: nodeProgram)
        makeApp()
        fake("codesign", "exit 0")
        fake("openssl", "[ -n \"$DEVSITE_TEST_ADMIN_UP\" ] || exit 1\n/bin/cat <<'PEM'\n\(Pki.shared.served)PEM")
        fake("security", """
        case "$1" in
        find-generic-password) echo '    "icmt"<blob>="Only devsite.app reads this secret with no prompt."' ;;
        *) exit 0 ;;
        esac
        """)
    }

    deinit {
        for server in servers {
            server.stop()
        }
        try? FileManager.default.removeItem(atPath: dir)
    }

    func makeApp() {
        makeApp(version: "0.0.0")
    }

    /// A stand-in devsite.app whose executable links to the program the stand-in node names.
    func makeApp(version: String) {
        let contents = "\(systemRoot)/Applications/devsite.app/Contents"
        write(
            "<plist><dict><key>CFBundleShortVersionString</key><string>\(version)</string></dict></plist>",
            to: "\(contents)/Info.plist",
        )
        try? FileManager.default.createDirectory(atPath: "\(contents)/MacOS", withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(
            atPath: "\(contents)/MacOS/devsite",
            withDestinationPath: nodeProgram,
        )
    }

    func removeApp() {
        try? FileManager.default.removeItem(atPath: "\(systemRoot)/Applications/devsite.app")
    }

    /// A stand-in program: a name goes on PATH, a full path goes under the scratch system root. It logs each call, then runs `script` in sh.
    func fake(_ name: String, _ script: String) {
        let path = name.hasPrefix("/") ? "\(systemRoot)\(name)" : "\(bin)/\(name)"
        write("#!/bin/sh\nprintf '%s\\n' \"\(name) $*\" >> '\(callLog)'\n\(script)\n", to: path)
        chmod(path, 0o755)
    }

    /// Caddy's admin API answers with `routes` on srv0, and Homebrew's Caddy runs as `brew services` runs it, as the user, with the environment its formula sets.
    func caddyRuns(routes: [[String: Any]]) throws {
        try caddyRuns(routes: routes, extra: [:])
    }

    func caddyRuns(routes: [[String: Any]], extra: [String: (Int, String)]) throws {
        try adminAnswers(routes: routes, extra: extra)
        caddyProcess(
            "\(prefix)/opt/caddy/bin/caddy run --config \(caddyfile)", pid: 701, servicePid: 701,
            environment: "XDG_DATA_HOME=\(prefix)/var/lib",
        )
    }

    /// Caddy's admin API answers with `routes` on srv0 and any other path given, and serves certificates on 443; no Caddy shows in ps.
    func adminAnswers(routes: [[String: Any]]) throws {
        try adminAnswers(routes: routes, extra: [:])
    }

    func adminAnswers(routes: [[String: Any]], extra: [String: (Int, String)]) throws {
        try adminAnswers(routes: routes, extra: extra, whileUp: false)
    }

    /// whileUp: the admin API answers only while caddyUp exists, as a Caddy that a stand-in start brings up. Each request goes to adminRequests.
    func adminAnswers(routes: [[String: Any]], extra: [String: (Int, String)], whileUp: Bool) throws {
        var paths: [String: (Int, String)] = ["/config/apps/http/servers": (200, json(["srv0": ["routes": routes]]))]
        paths.merge(extra) { $1 }
        let admin = try HttpStandIn(paths, answersWhile: whileUp ? caddyUp : nil, log: "\(dir)/admin-requests.log")
        servers.append(admin)
        env["DEVSITE_CADDY_ADMIN"] = admin.url
        env["DEVSITE_TEST_ADMIN_UP"] = "1"
    }

    /// ps shows a `caddy run` with these args, and its environment unless it runs as root, as ps shows only the user's own; `brew services info` names servicePid.
    func caddyProcess(_ args: String) {
        caddyProcess(args, StandInProcess())
    }

    func caddyProcess(_ args: String, servicePid: Int?) {
        caddyProcess(args, StandInProcess(servicePid: servicePid))
    }

    func caddyProcess(_ args: String, pid: Int, ppid: Int) {
        caddyProcess(args, StandInProcess(pid: pid, ppid: ppid))
    }

    func caddyProcess(_ args: String, user: String) {
        caddyProcess(args, StandInProcess(user: user))
    }

    func caddyProcess(_ args: String, pid: Int) {
        caddyProcess(args, StandInProcess(pid: pid))
    }

    func caddyProcess(_ args: String, pid: Int, servicePid: Int?, environment: String) {
        caddyProcess(args, StandInProcess(pid: pid, servicePid: servicePid, environment: environment))
    }

    private func caddyProcess(_ args: String, _ process: StandInProcess) {
        let row = "  \(process.pid)  \(process.ppid) \(process.user)  \(args)"
        let shownEnvironment = process.user == "root" ? "" : "echo '\(args) HOME=\(home) \(process.environment)'"
        fake("ps", """
        case "$1" in
        -axo) echo '    1     0 root  /sbin/launchd'; echo '\(row)' ;;
        -E) \(shownEnvironment.isEmpty ? ":" : shownEnvironment) ;;
        esac
        """)
        brew(servicePid: process.servicePid, prefix: "/opt/homebrew")
    }

    /// `brew services info caddy` names servicePid, and `brew --prefix` names prefix.
    func brew(prefix: String) {
        brew(servicePid: nil, prefix: prefix)
    }

    func brew(servicePid: Int?, prefix: String) {
        let info: [String: Any] = [
            "name": "caddy", "pid": servicePid.map { $0 as Any } ?? NSNull(), "loaded": true,
            "log_path": "\(self.prefix)/var/log/caddy.log",
        ]
        let service = json([info])
        fake("brew", """
        case "$1" in
        --prefix) echo '\(prefix)' ;;
        services) echo '\(service)' ;;
        esac
        """)
    }

    /// devsite's settings file in the scratch home.
    func settings(_ value: [String: Any]) {
        write(json(value), to: "\(home)/Library/Application Support/devsite/config.json")
    }

    /// The devsite node answers `GET /status` with these projects and fields, and `GET /peers` with `peers`. Each project is web's folder in the repo unless given.
    func nodeAnswers() throws {
        try nodeAnswers(projects: ["web": [:]], status: [:], peers: [])
    }

    func nodeAnswers(projects: [String: [String: String]]) throws {
        try nodeAnswers(projects: projects, status: [:], peers: [])
    }

    func nodeAnswers(status: [String: Any]) throws {
        try nodeAnswers(projects: ["web": [:]], status: status, peers: [])
    }

    func nodeAnswers(peers: [[String: Any]]) throws {
        try nodeAnswers(projects: ["web": [:]], status: [:], peers: peers)
    }

    func nodeAnswers(status: [String: Any], peers: [[String: Any]]) throws {
        try nodeAnswers(projects: ["web": [:]], status: status, peers: peers)
    }

    func nodeAnswers(projects: [String: [String: String]], status: [String: Any], peers: [[String: Any]]) throws {
        try nodeAnswers(projects: projects, status: status, peers: peers, extra: [:], whileUp: false)
    }

    func nodeAnswers(
        projects: [String: [String: String]], status: [String: Any], peers: [[String: Any]],
        extra: [String: (Int, String)], whileUp: Bool,
    ) throws {
        let known = projects.mapValues { fields -> [String: Any] in
            [
                "folder": fields["folder"] ?? "\(repo)/apps/web", "devsiteVersion": fields["devsiteVersion"] ?? "",
                "live": fields["live"] == "true", "port": 52011,
            ]
        }
        var body: [String: Any] = [
            "version": "0.0.0", "pid": 4242, "runtime": nodeProgram, "projects": known, "tailnetListeners": [],
        ]
        body.merge(status) { $1 }
        var paths: [String: (Int, String)] = ["/status": (200, json(body)), "/peers": (200, json(peers))]
        paths.merge(extra) { $1 }
        let node = try HttpStandIn(paths, answersWhile: whileUp ? nodeUp : nil, log: "\(dir)/node-requests.log")
        servers.append(node)
        env["DEVSITE_NODE"] = node.url
    }

    /// Every file under the prefix with its content: a run that wrote nothing leaves it equal.
    func snapshot() -> [String: String] {
        var out: [String: String] = [:]
        let files = FileManager.default.enumerator(atPath: prefix)?.allObjects as? [String] ?? []
        for file in files {
            out[file] = try? String(contentsOfFile: "\(prefix)/\(file)", encoding: .utf8)
        }
        return out
    }

    func run() -> Run {
        run(["doctor"], cwd: repo)
    }

    func run(cwd: String) -> Run {
        run(["doctor"], cwd: cwd)
    }

    func run(_ args: [String]) -> Run {
        run(args, cwd: repo)
    }

    private func run(_ args: [String], cwd: String) -> Run {
        run(args, cwd: cwd, input: Input())
    }

    /// Runs with a terminal as stdin, as in a person's shell, and types keys there once the program asks "Apply these changes?".
    func run(_ args: [String], typing keys: String) -> Run {
        run(args, cwd: repo, input: Input(keys: [(applyPrompt, keys)]))
    }

    /// Runs with `input`: stdin a pipe that carries its text, or a terminal; each key sequence is typed once the program prints its prompt.
    func run(_ args: [String], input: Input) -> Run {
        run(args, cwd: repo, input: input)
    }

    private func run(_ args: [String], cwd: String, input: Input) -> Run {
        try? FileManager.default.removeItem(atPath: callLog)
        let environment = [
            "PATH": bin,
            "DEVSITE_USER_HOME": home,
            "DEVSITE_SYSTEM_ROOT": systemRoot,
            "DEVSITE_BREW_PREFIX": prefix,
            "DEVSITE_CADDY_ADMIN": closedUrl,
            "DEVSITE_NODE": closedUrl,
            "TMPDIR": "\(dir)/",
        ].merging(env) { $1 }
        let ran = runProgram(args, env: environment, cwd: cwd, input: input)
        let calls = (try? String(contentsOfFile: callLog, encoding: .utf8)) ?? ""
        let result = Run(
            status: ran.status,
            stdout: ran.stdout,
            stderr: ran.stderr,
            calls: calls.split(separator: "\n").map(String.init),
        )
        recordScenario(args, input: input, result)
        return result
    }
}
