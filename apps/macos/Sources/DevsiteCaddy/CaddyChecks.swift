// Caddy's checks: its install, its firewall entry, devsite's route, and its certificates. `doctor` prints them, and the setup plans a step for each red one that has a step.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps
import Foundation

extension CheckId {
    static let caddyKnown = CheckId("caddy-known")
    static let caddyInstalled = CheckId("caddy-installed")
    static let caddyFirewall = CheckId("caddy-firewall")
    static let caddyProgram = CheckId("caddy-program")
    package static let caddyAdmin = CheckId("caddy-admin")
    static let caddyRoute = CheckId("caddy-route")
    static let caddyGuard = CheckId("caddy-guard")
    static let caddyShadow = CheckId("caddy-shadow")
    static let caddyChain = CheckId("caddy-chain")
    static let caddyTrust = CheckId("caddy-trust")
}

extension Set<CheckId> {
    /// What a load of devsite's config into Caddy changes.
    static let caddyLoad: Set = [.caddyRoute, .caddyGuard, .caddyShadow, .caddyChain]
    /// What a start of Caddy changes: it reads the config a load would bring.
    static let caddyStart: Set = caddyLoad.union([.caddyAdmin])
}

// MARK: - Caddy's route

/// The route the setup writes for every devsite name: the first route that names both.
private let nodeRouteHosts = nameSuffixes.map { "*\($0)" }
/// A name no project uses, for the routes that come before devsite's.
private let probeHosts = [probeName, "devsite-check.localhost"]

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

private func routeChecks(_ servers: [String: Any]) -> [Check] {
    let routeLabel = "Caddy has devsite's route for *.internal and *.localhost"
    guard let found = findNodeRoute(servers) else {
        return [.red(.caddyRoute, routeLabel, "no route names *.internal and *.localhost", fix: initFix, hasStep: true)]
    }
    let guardLabel = "devsite's route starts with the LAN guard"
    let letsIn = sourcesGuardLetsIn(found.routes[found.index])
    let guardFault = letsIn.map { "the guard lets \($0.joined(separator: ", ")) in" } ?? "the guard is missing"
    var checks: [Check] = [
        .green(.caddyRoute, routeLabel, hasStep: true),
        letsIn?.isEmpty == true
            ? .green(.caddyGuard, guardLabel, hasStep: true)
            : .red(
                .caddyGuard,
                guardLabel,
                "\(guardFault), so the LAN reaches the dev servers",
                fix: initFix,
                hasStep: true,
            ),
    ]
    let shadowLabel = "no route before devsite's takes its names"
    let before = found.routes[..<found.index].firstIndex { route in probeHosts.contains { matchesHost(route, $0) } }
    if let before {
        checks.append(.red(
            .caddyShadow, shadowLabel,
            "route \(before) of server \(found.server) (\(describeRoute(found.routes[before]))) comes first",
            fix: """
            delete that route from Caddy's config: a site block in your Caddyfile, \
            or a route another tool added at runtime
            """,
        ))
    } else {
        checks.append(.green(.caddyShadow, shadowLabel, hasStep: true))
    }
    return checks
}

// MARK: - The certificate checks

private let chainLabel = "the served certificate chains to the CA in Caddy's storage"
private let trustLabel = "that CA is trusted in the keychain"
private let adminLabel = "Caddy's admin API answers"

/// The name the certificate checks open: Caddy signs a certificate at a name's first TLS handshake, only for a project the node knows, and makes its CA for the first one.
package enum CertTarget {
    case host(String)
    case skip(String)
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
            return [.skipped(.caddyChain, chainLabel, why), trustCheck(rootFile, storage, noRoot: why)]
        case let .host(host):
            return certChecks(of: host, rootFile, storage, adminUp: adminUp)
        }
    }

    /// A machine with no CA yet still needs the trust step: `caddy trust` makes the CA.
    private func trustCheck(_ rootFile: String?, _ storage: Storage, noRoot: String) -> Check {
        guard let rootFile, exists(rootFile) else { return .skipped(.caddyTrust, trustLabel, noRoot, hasStep: true) }
        let place = storage.root == nil ? "the CA Caddy's admin API gives" : rootFile
        return isTrusted(rootFile)
            ? .green(.caddyTrust, trustLabel, place)
            : .red(.caddyTrust, trustLabel, place, fix: initFix, hasStep: true)
    }

    private func certChecks(of host: String, _ rootFile: String?, _ storage: Storage, adminUp: Bool) -> [Check] {
        guard let rootFile else {
            let detail = "devsite cannot read \(storage.source), and Caddy's admin API gives no CA"
            return [.skipped(.caddyChain, chainLabel, detail), .skipped(.caddyTrust, trustLabel, detail)]
        }
        guard exists(rootFile) else {
            return [
                .red(.caddyChain, chainLabel, "no CA at \(rootFile)", fix: initFix, hasStep: true),
                .skipped(.caddyTrust, trustLabel, "no CA to check", hasStep: true),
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
            checks.append(.skipped(.caddyChain, chainLabel, "Caddy's admin API does not answer"))
        } else if chain.isEmpty {
            checks.append(.red(
                .caddyChain, chainLabel, "no certificate served for \(host) on 127.0.0.1:443", fix: initFix,
                hasStep: true,
            ))
        } else if let root, chains(chain, to: root) {
            checks.append(.green(.caddyChain, chainLabel, host, hasStep: true))
        } else {
            checks.append(.red(
                .caddyChain, chainLabel, "\(host) is served a certificate from another CA", fix: initFix, hasStep: true,
            ))
        }
        checks.append(trustCheck(rootFile, storage, noRoot: "no CA to check"))
        return checks
    }

    /// Who starts a Caddy whose admin API is down: the setup, for a Homebrew Caddy that does not run and has a Caddyfile; the user, for a Caddy that runs (its admin API sits elsewhere or is off), one of a kind devsite does not know, or one the caddy.run setting hands over.
    private func adminDown(_ install: KnownInstall, why: String, runManual: Bool) -> Check {
        let label = adminLabel
        if let running = install.running {
            let config = install.config.path ?? "Caddy's config"
            return .red(
                .caddyAdmin, label,
                "\(why) at \(adminBase), but Caddy runs (pid \(running.pid))",
                fix: "make Caddy's admin API listen on \(adminBase): the admin option in \(config)",
            )
        }
        guard case .homebrew = install.kind else {
            return .red(.caddyAdmin, label, why, fix: "start Caddy the way you run it")
        }
        // A start runs Homebrew's Caddyfile, so a Caddy with another config is the user's to start.
        let hasStep = install.config.caddyfilePath != nil
        let fix = if runManual {
            """
            start Caddy the way you run it, with its admin API on \(adminBase); \(manualNote("caddy.run")), \
            so init does not start Caddy
            """
        } else {
            hasStep ? initFix : "start Caddy the way you run it"
        }
        return .red(.caddyAdmin, label, why, fix: fix, hasStep: hasStep)
    }

    /// The firewall lets loopback through, so a block shows only to other machines: their `.internal` requests close during the TLS handshake. None when the firewall is off or no Caddy runs.
    private func caddyFirewallChecks(_ install: KnownInstall) -> [Check] {
        guard let running = install.running, exists(running.binary), firewall.isOn else { return [] }
        let label = "the macOS firewall lets other machines reach Caddy"
        let listed = firewallListCheck(.caddyFirewall, label, resolvedPath(running.binary))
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
            return .red(.caddyProgram, label, why, fix: initFix, hasStep: true)
        }
        return .green(.caddyProgram, label)
    }

    /// runManual: as for adminDown.
    private func knownCaddyChecks(
        _ install: KnownInstall, _ storage: Storage, cert: CertTarget, runManual: Bool, firewallWatcher: [Check],
    ) async -> [Check] {
        let installLabel = "Caddy is installed"
        let installCheck: Check = if case let .homebrew(prefix) = install.kind, !install.installed {
            .red(
                .caddyInstalled, installLabel, "Homebrew has no caddy formula at \(prefix)", fix: initFix,
                hasStep: true,
            )
        } else {
            .green(.caddyInstalled, installLabel, describeKind(install))
        }
        var checks = [installCheck]
        checks += caddyFirewallChecks(install)
        checks += firewallWatcher
        let admin = await caddy("/config/apps/http/servers")
        let adminUp = admin?.succeeded == true
        if let admin, admin.succeeded {
            checks.append(.green(.caddyAdmin, adminLabel))
            checks += routeChecks(admin.json() as? [String: Any] ?? [:])
        } else {
            let why = admin.map { "HTTP \($0.status) for its HTTP servers" } ?? "no answer"
            checks.append(adminDown(install, why: why, runManual: runManual))
            checks.append(.skipped(.caddyRoute, "devsite's route", "it needs the admin API"))
        }
        checks += await certChecks(cert, storage, adminUp: adminUp)
        return checks
    }

    /// cert: the name the certificate checks open, or why they are skipped. firewallWatcher: the check of devsite's Caddy firewall watcher, which `doctor` shows beside Caddy's own firewall check.
    package func caddyChecks(
        _ caddy: FoundCaddy, _ settings: Settings, cert: CertTarget, firewallWatcher: [Check],
        for printer: ChecksPrinter,
    ) async -> [Check] {
        switch caddy {
        case let .unknown(why):
            return [.red(.caddyKnown, "devsite knows this machine's Caddy install", why, fix: unknownFix())]
        case let .known(install, storage):
            let checks = await knownCaddyChecks(
                install, storage, cert: cert, runManual: settings.caddyRunManual, firewallWatcher: firewallWatcher,
            )
            return withLoadFixes(checks, install, settings, for: printer)
        }
    }

    /// The fixes of the checks a load of Caddy's config would fix, for the Caddys the setup loads no config into: one whose JSON it prints for the user, and one with no config file that already holds devsite's route.
    private func withLoadFixes(
        _ checks: [Check], _ install: KnownInstall, _ settings: Settings, for printer: ChecksPrinter,
    ) -> [Check] {
        let fix: String
        let hasStep: Bool
        if setupPrintsJson(install, settings) {
            fix = printer == .doctor ? jsonFix : jsonFixInSetup
            hasStep = true
        } else if case .api = install.config,
                  !checks.contains(where: { $0.needsStep(in: [.caddyRoute, .caddyGuard]) })
        {
            let port = "Caddy must hold port 443: `lsof -nP -iTCP:443 -sTCP:LISTEN` names the program that does"
            fix = printer == .doctor ? "\(initFix); if this stays red, \(port)" : port
            hasStep = false
        } else {
            return checks
        }
        return checks.map { check in
            guard check.needsStep(in: .caddyLoad) else { return check }
            var changed = check
            changed.state = .red(fix: fix)
            changed.hasStep = hasStep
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
