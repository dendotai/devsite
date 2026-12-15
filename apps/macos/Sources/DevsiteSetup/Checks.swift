// The checks `doctor` prints, and the setup plans a step for each red one that carries a repair: the devsite node's, Caddy's, and the other machines'.
import DevsiteMachine
import Foundation

let initFix = "run `bunx devsite init`"

/// What the setup does about a check that is not green. A check with no repair is one the setup only reports.
enum Repair {
    case install
    case start
    case load
    case trust
    case runDnsmasq
    case tailscaleSecret
    case limitSecret
    case node
    case unblockNode
    case unblockCaddy
    case restartCaddy
    case caddyFirewallWatcher
}

enum CheckState {
    case green
    case red(fix: String)
    case skipped
}

struct Check {
    var state: CheckState
    let label: String
    var detail: String?
    var repair: Repair?

    static func green(_ label: String) -> Check {
        green(label, nil, repair: nil)
    }

    static func green(_ label: String, _ detail: String?) -> Check {
        green(label, detail, repair: nil)
    }

    static func green(_ label: String, repair: Repair?) -> Check {
        green(label, nil, repair: repair)
    }

    static func green(_ label: String, _ detail: String?, repair: Repair?) -> Check {
        Check(state: .green, label: label, detail: detail, repair: repair)
    }

    static func red(_ label: String, _ detail: String?, fix: String) -> Check {
        red(label, detail, fix: fix, repair: nil)
    }

    static func red(_ label: String, _ detail: String?, fix: String, repair: Repair?) -> Check {
        Check(state: .red(fix: fix), label: label, detail: detail, repair: repair)
    }

    static func skipped(_ label: String, _ detail: String) -> Check {
        skipped(label, detail, repair: nil)
    }

    static func skipped(_ label: String, _ detail: String, repair: Repair?) -> Check {
        Check(state: .skipped, label: label, detail: detail, repair: repair)
    }

    var isRed: Bool {
        if case .red = state {
            return true
        }
        return false
    }
}

extension Context {
    func printSection(_ heading: String, _ checks: [Check]) {
        write("\n\(paint(.bold, heading))\n")
        for check in checks {
            let mark = switch check.state {
            case .green: paint(.green, "✓")
            case .red: paint(.red, "✗")
            case .skipped: "–"
            }
            let detail = check.detail.map { paint(.dim, " — \($0)") } ?? ""
            write("  \(mark) \(check.label)\(detail)\n")
            if case let .red(fix) = check.state {
                write("      fix: \(fix)\n")
            }
        }
    }
}

// MARK: - Caddy's route

/// The route the setup writes for every devsite name: the first route that names both.
private let nodeRouteHosts = ["*.internal", "*.localhost"]
/// A name no project uses, for the routes that come before devsite's.
private let probeHosts = ["devsite-check.internal", "devsite-check.localhost"]

private func hosts(of route: [String: Any]) -> [[String]?] {
    (route["match"] as? [[String: Any]] ?? []).map { $0["host"] as? [String] }
}

/// Caddy's host matcher (modules/caddyhttp/matchers.go): each `*` stands for one label in any position, and the label counts must be equal. A match set with no host matcher matches every host.
private func matchesHost(_ route: [String: Any], _ host: String) -> Bool {
    let sets = hosts(of: route)
    if sets.isEmpty {
        return true
    }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    return sets.contains { set in
        guard let set else { return true }
        return set.contains { pattern in
            let parts = pattern.lowercased().split(separator: ".", omittingEmptySubsequences: false)
            return parts.count == labels.count && zip(parts, labels).allSatisfy { $0 == "*" || $0 == $1 }
        }
    }
}

private func describeRoute(_ route: [String: Any]) -> String {
    let names = hosts(of: route).flatMap { $0 ?? [] }
    return names.isEmpty ? "every host" : names.joined(separator: ", ")
}

private struct NodeRoute {
    let server: String
    let routes: [[String: Any]]
    let index: Int
}

/// The servers in name order, as JSONSerialization keeps no key order: a Caddyfile's servers are srv0, srv1, and on.
private func findNodeRoute(_ servers: [String: Any]) -> NodeRoute? {
    for name in servers.keys.sorted() {
        let routes = (servers[name] as? [String: Any])?["routes"] as? [[String: Any]] ?? []
        let index = routes.firstIndex { route in
            hosts(of: route).contains { set in nodeRouteHosts.allSatisfy { (set ?? []).contains($0) } }
        }
        if let index {
            return NodeRoute(server: name, routes: routes, index: index)
        }
    }
    return nil
}

/// The sources outside the allowed ones that the guard of a route lets in, or nil when the route starts with no guard. A guard starts the way Caddy's adapter makes devsite's guard lines: a subroute whose first route aborts every request from outside the sources it lists. A guard that allows fewer sources still keeps the LAN out, so it lets in none.
private func sourcesGuardLetsIn(_ route: [String: Any]) -> [String]? {
    guard let sub = (route["handle"] as? [[String: Any]])?.first, sub["handler"] as? String == "subroute",
          let first = (sub["routes"] as? [[String: Any]])?.first,
          let match = first["match"] as? [[String: Any]], match.count == 1,
          let not = match[0]["not"] as? [[String: Any]], not.count == 1,
          let ranges = (not[0]["remote_ip"] as? [String: Any])?["ranges"] as? [String],
          let handle = first["handle"] as? [[String: Any]], handle.count == 1,
          handle[0]["handler"] as? String == "static_response", handle[0]["abort"] as? Bool == true
    else { return nil }
    return ranges.filter { !allowedSources.contains($0) }
}

private func routeChecks(_ servers: [String: Any]) -> [Check] {
    let routeLabel = "Caddy has devsite's route for *.internal and *.localhost"
    guard let found = findNodeRoute(servers) else {
        return [.red(routeLabel, "no route names *.internal and *.localhost", fix: initFix, repair: .load)]
    }
    let guardLabel = "devsite's route starts with the LAN guard"
    let letsIn = sourcesGuardLetsIn(found.routes[found.index])
    let guardFault = letsIn.map { "the guard lets \($0.joined(separator: ", ")) in" } ?? "the guard is missing"
    var checks: [Check] = [
        .green(routeLabel, repair: .load),
        letsIn?.isEmpty == true
            ? .green(guardLabel, repair: .load)
            : .red(guardLabel, "\(guardFault), so the LAN reaches the dev servers", fix: initFix, repair: .load),
    ]
    let shadowLabel = "no route before devsite's takes its names"
    let before = found.routes[..<found.index].firstIndex { route in probeHosts.contains { matchesHost(route, $0) } }
    if let before {
        checks.append(.red(
            shadowLabel,
            "route \(before) of server \(found.server) (\(describeRoute(found.routes[before]))) comes first",
            fix: """
            delete that route from Caddy's config: a site block in your Caddyfile, \
            or a route another tool added at runtime
            """,
        ))
    } else {
        checks.append(.green(shadowLabel, repair: .load))
    }
    return checks
}

// MARK: - The certificate checks

let chainLabel = "the served certificate chains to the CA in Caddy's storage"
private let trustLabel = "that CA is trusted in the keychain"
let adminLabel = "Caddy's admin API answers"

/// The name the certificate checks open: Caddy signs a certificate at a name's first TLS handshake, only for a project the node knows, and makes its CA for the first one.
enum CertTarget {
    case host(String)
    case skip(String)
}

func certTarget(_ node: NodeAnswer) -> CertTarget {
    guard case let .answered(status) = node else { return .skip("the devsite node does not answer") }
    guard let name = status.projects.keys.sorted().first else { return .skip("no project has run on this machine yet") }
    return .host("\(name).internal")
}

extension Context {
    private func certChecks(_ target: CertTarget, _ storage: Storage, adminUp: Bool) async -> [Check] {
        // doctor writes nothing that outlives the run, so the admin API's root goes to a temp file the check deletes.
        let temp = "\(NSTemporaryDirectory())devsite-caddy-root-\(getpid()).crt"
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let rootFile = await caRootFile(storage, fallback: temp)
        switch target {
        case let .skip(why):
            // The trust of the root needs no served certificate, so it is checked with none.
            return [.skipped(chainLabel, why), trustCheck(rootFile, storage, noRoot: why)]
        case let .host(host):
            return certChecks(of: host, rootFile, storage, adminUp: adminUp)
        }
    }

    /// A machine with no CA yet still needs the trust step: `caddy trust` makes the CA.
    private func trustCheck(_ rootFile: String?, _ storage: Storage, noRoot: String) -> Check {
        guard let rootFile, exists(rootFile) else { return .skipped(trustLabel, noRoot, repair: .trust) }
        // verify-cert reads the keychain's trust settings and needs no sudo: exit 0 means trusted.
        let trusted = exec("security", ["verify-cert", "-c", rootFile, "-p", "ssl"], seconds: TimeLimit.slow)
        let place = storage.root == nil ? "the CA Caddy's admin API gives" : rootFile
        return trusted.status == 0
            ? .green(trustLabel, place)
            : .red(trustLabel, place, fix: initFix, repair: .trust)
    }

    private func certChecks(of host: String, _ rootFile: String?, _ storage: Storage, adminUp: Bool) -> [Check] {
        guard let rootFile else {
            let detail = "devsite cannot read \(storage.source), and Caddy's admin API gives no CA"
            return [.skipped(chainLabel, detail), .skipped(trustLabel, detail)]
        }
        guard exists(rootFile) else {
            return [
                .red(chainLabel, "no CA at \(rootFile)", fix: initFix, repair: .load),
                .skipped(trustLabel, "no CA to check", repair: .trust),
            ]
        }
        // The three red chain results below mean the running Caddy does not use this storage; a load of the Caddyfile switches it there.
        let root = readText(rootFile).flatMap(pemCertificates)?.first
        // To 127.0.0.1 with the host as SNI, so the check needs no DNS. stdin is closed, so s_client ends after the handshake.
        let served = exec(
            "openssl",
            ["s_client", "-connect", "127.0.0.1:443", "-servername", host, "-showcerts"],
            seconds: TimeLimit.read,
        )
        let chain = pemCertificates(served.raw) ?? []
        var checks: [Check] = []
        if chain.isEmpty, !adminUp {
            // With the admin API down, an empty 443 says only what the admin API check already said, and a load cannot fix it.
            checks.append(.skipped(chainLabel, "Caddy's admin API does not answer"))
        } else if chain.isEmpty {
            checks.append(.red(
                chainLabel, "no certificate served for \(host) on 127.0.0.1:443", fix: initFix, repair: .load,
            ))
        } else if let root, chains(chain, to: root) {
            checks.append(.green(chainLabel, host, repair: .load))
        } else {
            checks.append(.red(
                chainLabel, "\(host) is served a certificate from another CA", fix: initFix, repair: .load,
            ))
        }
        checks.append(trustCheck(rootFile, storage, noRoot: "no CA to check"))
        return checks
    }

    /// Who starts a Caddy whose admin API is down: the setup, for a Homebrew Caddy that does not run; the user, for a Caddy that runs (its admin API sits elsewhere or is off), one of a kind devsite does not know, or one the caddy.run setting hands over.
    private func adminDown(_ install: KnownInstall, why: String, runManual: Bool) -> Check {
        let label = adminLabel
        if let running = install.running {
            let config = install.config.path ?? "Caddy's config"
            return .red(
                label,
                "\(why) at \(adminBase), but Caddy runs (pid \(running.pid))",
                fix: "make Caddy's admin API listen on \(adminBase): the admin option in \(config)",
            )
        }
        guard case .homebrew = install.kind else { return .red(label, why, fix: "start Caddy the way you run it") }
        let fix = runManual
            ? """
            start Caddy the way you run it, with its admin API on \(adminBase); \(manualNote("caddy.run")), \
            so init does not start Caddy
            """
            : initFix
        return .red(label, why, fix: fix, repair: .start)
    }

    /// The firewall lets loopback through, so a block shows only to other machines: their `.internal` requests close during the TLS handshake. None when the firewall is off or no Caddy runs.
    private func caddyFirewallChecks(_ install: KnownInstall) -> [Check] {
        guard let running = install.running, exists(running.binary), firewall.isOn else { return [] }
        let label = "the macOS firewall lets other machines reach Caddy"
        let listed = firewallListCheck(label, resolvedPath(running.binary), repair: .unblockCaddy)
        return [listed] + (runningProgramCheck(running).map { [$0] } ?? [])
    }

    /// A `brew upgrade` deletes the program a running Caddy started from and leaves that Caddy running; the firewall then finds no path for the process and drops other machines' connections, whatever it lists (#250). nil when lsof names no program.
    private func runningProgramCheck(_ running: CaddyProcess) -> Check? {
        let lsof = exec("lsof", ["-a", "-p", "\(running.pid)", "-d", "txt", "-Fn"], seconds: TimeLimit.read)
        guard let match = lsof.out.firstMatch(of: /^n(.+)$/.anchorsMatchLineEndings()) else { return nil }
        let program = String(match.1)
        let label = "the running Caddy is the installed one"
        guard exists(program) else {
            let why = "pid \(running.pid) runs \(program), which no longer exists, "
                + "so the macOS firewall drops other machines' connections to it"
            return .red(label, why, fix: initFix, repair: .restartCaddy)
        }
        return .green(label)
    }

    /// cert: the name the certificate checks open, or why they are skipped. runManual: as for adminDown. loadFix: the fix of a check a load would fix, for a Caddy that the setup prints devsite's JSON for in place of a load.
    func caddyChecks(
        _ install: KnownInstall, _ storage: Storage, cert: CertTarget, runManual: Bool, loadFix: String?,
    ) async -> [Check] {
        let installLabel = "Caddy is installed"
        var checks: [Check] = if case let .homebrew(prefix) = install.kind, !install.installed {
            [.red(installLabel, "Homebrew has no caddy formula at \(prefix)", fix: initFix, repair: .install)]
        } else {
            [.green(installLabel, describeKind(install))]
        }
        checks += caddyFirewallChecks(install)
        checks += caddyFirewallWatcherCheck(install).map { [$0] } ?? []
        let admin = await caddy("/config/apps/http/servers")
        let adminUp = admin?.succeeded == true
        if let admin, admin.succeeded {
            checks.append(.green(adminLabel))
            checks += routeChecks(admin.json() as? [String: Any] ?? [:])
        } else {
            let why = admin.map { "HTTP \($0.status) for its HTTP servers" } ?? "no answer"
            checks.append(adminDown(install, why: why, runManual: runManual))
            checks.append(.skipped("devsite's route", "it needs the admin API"))
        }
        checks += await certChecks(cert, storage, adminUp: adminUp)
        guard let loadFix else { return checks }
        return checks.map { check in
            guard check.isRed, check.repair == .load else { return check }
            var changed = check
            changed.state = .red(fix: loadFix)
            return changed
        }
    }
}

let jsonFix = "\(initFix), then add the JSON it prints to your Caddy config"

/// Where the setup cannot put devsite's objects into Caddy, it prints them as JSON for the user to add: a Caddy with no config file whose loads the caddy.run setting hands to the user (a write through the admin API is the load), or a config file that is not JSON.
func setupPrintsJson(_ install: KnownInstall, _ settings: Settings) -> Bool {
    switch install.config {
    case .caddyfile:
        false
    case .api:
        settings.caddyRunManual
    case let .json(path):
        readJsonConfig(path) == nil
    }
}
