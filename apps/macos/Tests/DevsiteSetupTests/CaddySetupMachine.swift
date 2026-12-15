// The scratch machine's parts for the tests of `devsite setup`'s Caddy steps: the Caddyfiles they start from, a stand-in `caddy` and `brew`, and a sudo that records its call.
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

/// A Caddyfile with a global options block of the user's own, as the setup leaves it: the setup keeps the block as it is.
let userCaddyfile = """
{
\temail dev@example.com
\tstorage file_system {
\t\troot "STORAGE"
\t}
\ton_demand_tls {
\t\task http://127.0.0.1:47380/tls-allowed
\t}
}

import devsite.d/*.caddy # devsite

"""

let bindWithSite = """
{
\tdefault_bind 127.0.0.1 100.64.0.9
}

import devsite.d/*.caddy # devsite

notes.localhost {
\trespond "mine"
}

"""

let pageText = "the devsite node is not running"
let restartNote = """
Caddy runs with no --config and no --resume: a restart drops devsite's route; \
start Caddy with --resume, or run bunx devsite init after each restart.
"""

var userSite: [String: Any] {
    ["match": [["host": ["site.example.com"]]], "handle": [], "terminal": true]
}

var runtimeRoute: [String: Any] {
    ["match": [["host": ["api.example.internal"]]], "handle": [], "terminal": true]
}

/// What `caddy adapt` makes of devsite's files: a server with devsite's route and its error route, devsite's TLS policy, and the ask.
private func adaptedDevsite(_ errorBody: String) -> [String: Any] {
    let server: [String: Any] = [
        "listen": [":443"],
        "routes": [nodeRoute()],
        "errors": ["routes": [["handle": [["handler": "static_response", "body": errorBody]]]]],
    ]
    let automation: [String: Any] = [
        "policies": [["subjects": ["*.internal", "*.localhost"], "on_demand": true]],
        "on_demand": ["permission": ["module": "http", "endpoint": "http://127.0.0.1:47380/tls-allowed"]],
    ]
    return ["apps": ["http": ["servers": ["srv0": server]], "tls": ["automation": automation]]]
}

extension Machine {
    /// devsite's route file as an older devsite left it, so the setup writes it again.
    func staleRoute() {
        write("# an older devsite\n\(readText("\(devsiteDir)/node.caddy") ?? "")", to: "\(devsiteDir)/node.caddy")
    }

    /// `caddy reload` succeeds; `caddy adapt` of the user's Caddyfile prints a config whose srv0 holds `routes` (nil: it fails), and of devsite's own files the config devsite's objects come from, with the page or its one-line answer. Each config it adapts is copied to adaptedInput.
    func caddyAnswers(routes: [[String: Any]]?) {
        write(json(adaptedDevsite(pageText)), to: "\(dir)/adapted-page.json")
        write(json(adaptedDevsite("the devsite node does not answer")), to: "\(dir)/adapted-text.json")
        let user = routes
            .map { "/bin/cat <<'JSON'\n\(json(["apps": ["http": ["servers": ["srv0": ["routes": $0]]]]]))\nJSON" }
            ?? "exit 1"
        fake("caddy", """
        case "$1" in
        adapt)
          /bin/cp "$3" '\(dir)/adapted-input'
          if /usr/bin/grep -q 'does not answer' "$3"; then /bin/cat '\(dir)/adapted-text.json'
          elif /usr/bin/grep -q '^(devsite-guard)' "$3"; then /bin/cat '\(dir)/adapted-page.json'
          else
          \(user)
          fi ;;
        esac
        """)
    }

    var adaptedInput: String {
        readText("\(dir)/adapted-input") ?? ""
    }

    /// `brew install caddy` lays out Homebrew's Caddy, and `brew services start caddy` brings up the admin API of adminAnswers(whileUp: true), unless startFails.
    func brewInstallsAndStarts(startFails: Bool) {
        let start = startFails ? ":" : "/usr/bin/touch '\(caddyUp)'"
        fake("brew", """
        case "$1 $2" in
        'install caddy') /bin/mkdir -p '\(prefix)/opt/caddy/bin' && : > '\(prefix)/opt/caddy/bin/caddy' ;;
        'services start') \(start) ;;
        'services info') echo '[]' ;;
        esac
        """)
    }

    /// Homebrew's Caddy runs as `user` with this Caddyfile, at pid 774.
    func caddyRunsAs(_ user: String) {
        caddyProcess("\(prefix)/opt/caddy/bin/caddy run --config \(caddyfile)", user: user)
    }

    var caddyfileText: String {
        readText(caddyfile) ?? ""
    }

    /// The files named `devsite.next.*` the setup left in its temp directory.
    var tempFiles: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasPrefix("devsite.next.") }
    }
}

/// sudo records its call and runs nothing, so a root step's files stay as they were.
func sudoRecords(_ machine: Machine) {
    machine.fake("sudo", "exit 0")
}

func afterRun(_ result: Run) -> String {
    result.stdout.components(separatedBy: "Checks after this run").last ?? ""
}

/// A machine as the setup leaves it, with Caddy running and the node answering.
func caddyMachine() throws -> Machine {
    try caddyMachine(caddyfile: userCaddyfile)
}

func caddyMachine(caddyfile: String) throws -> Machine {
    let machine = Machine(caddyfile: caddyfile)
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.caddyAnswers(routes: [nodeRoute()])
    return machine
}
