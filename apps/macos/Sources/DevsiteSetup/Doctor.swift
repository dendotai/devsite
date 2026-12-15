// `devsite doctor`: checks the devsite node first, prints how this machine is set up, then checks the outcomes devsite needs, whoever set them up. It writes nothing and runs no sudo, so it is safe to run any time; it exits 1 on any red check, so a script can use it as a gate.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps

extension CheckId {
    static let repoNames = CheckId("repo-names")
    static let repoNameHolder = CheckId("repo-name-holder")
}

/// Prints to the process's stdout and stderr; returns 1 on any red check.
package func doctorCommand(env: [String: String], cwd: String) async -> Int32 {
    await Context(env: env, cwd: cwd).doctor()
}

/// The Setup section names each place devsite writes, written or not, so a user sees every place to look.
private func pathOrMissing(_ path: String, _ missing: String) -> String {
    exists(path) ? path : "\(path) (\(missing))"
}

private func pathOrNotWritten(_ path: String) -> String {
    pathOrMissing(path, "not written")
}

/// Caddy's install with the storage devsite found for it.
private enum FoundCaddy {
    case unknown(why: String)
    case known(KnownInstall, Storage)
}

extension Context {
    /// As root, `doctor` would check the wrong user: `security verify-cert` reads the trust settings of the user who runs it, and with no `storage` line the storage path comes from root's home. A script that runs `doctor` under sudo gets exit 1, not a gate on the wrong keychain.
    private func refuseRoot() -> Bool {
        refuseRoot("doctor", sudoNote: "it never needs sudo", rerun: "bunx devsite doctor")
    }

    private func printSetup(_ caddy: FoundCaddy, _ dns: DnsmasqProbe) {
        func line(_ text: String) {
            write("  \(text)\n")
        }
        func dnsmasqLines() {
            let paths = dnsmasqPaths
            line("dnsmasq: \(describeDnsmasq(dns))")
            let rootFiles = [paths.conf, paths.watcher, paths.firewallAdded].map(pathOrNotWritten)
            line("devsite's root files: \(rootFiles.joined(separator: ", "))")
            line("devsite's dnsmasq LaunchDaemon: \(pathOrNotWritten(paths.plist))")
        }
        write("\n\(paint(.bold, "Setup"))\n")
        line("devsite's files: \(supportDir)")
        line("devsite's settings: \(settingsFile)")
        line("devsite.app: \(pathOrMissing(appPath, "not installed"))")
        line("devsite node log: \(nodeLog)")
        if case .missing = secretState() {
            line("Tailscale secret: \(secretItem) (not stored)")
        } else {
            line("Tailscale secret: \(secretItem)")
        }
        guard case let .known(install, storage) = caddy else {
            if case let .unknown(why) = caddy {
                line("Caddy: an install devsite does not know (\(why))")
            }
            dnsmasqLines()
            return
        }
        line("Caddy: \(describeKind(install))")
        line("Caddy config: \(install.config.path ?? "none") (\(install.configSource))")
        if case let .caddyfile(config) = install.config {
            line("devsite's Caddy config: \(install.devsiteDir)")
            let backups = ["\(config).pre-devsite", "\(config).bak"].map(pathOrNotWritten)
            line("Caddyfile backups: \(backups.joined(separator: ", "))")
        }
        line("Caddy log: \(install.log ?? "unknown")")
        let manager = install.manager
            ?? (install.installed ? "none, Caddy does not run" : "none, Caddy is not installed")
        line("Service manager: \(manager)")
        line("Runs as: \(install.user == .root ? "root" : "you") (\(install.userSource))")
        line("Caddy storage: \(storage.root ?? "not read by devsite") (\(storage.source))")
        dnsmasqLines()
    }

    /// A name the node holds for a folder outside this repo belongs to another project: the two would take turns at one URL.
    private func repoChecks(_ projects: [RepoProject], _ node: NodeAnswer) -> [Check] {
        guard case let .answered(status) = node else {
            return [.skipped(.repoNameHolder, "this repo's names on the devsite node", "the node does not answer")]
        }
        return projects.map { repo in
            let label = "\(repo.name) is used by this repo only"
            guard let held = status.projects[repo.name], held.folder != cwd, !held.folder.hasPrefix("\(cwd)/") else {
                return .green(.repoNameHolder, label)
            }
            return .red(
                .repoNameHolder, label, "the project in \(held.folder) uses it too",
                fix: "pick another devSite.name for \(repo.project)",
            )
        }
    }

    private func thisRepoChecks(_ node: NodeAnswer) -> [Check] {
        let namesLabel = "every devSite name of this repo is valid and used by one project only"
        let projects: [RepoProject]
        do {
            projects = try discoverProjects(cwd)
        } catch {
            let bad = Check.red(.repoNames, namesLabel, error.message, fix: "edit that devSite.name")
            printSection("This repo (\(cwd))", [bad])
            return [bad]
        }
        guard !projects.isEmpty else {
            write("\nSkipped the checks of this repo: no package.json#devSite in \(cwd).\n")
            return []
        }
        let checks = [Check.green(.repoNames, namesLabel)] + repoChecks(projects, node)
        printSection("This repo (\(cwd))", checks)
        return checks
    }

    func doctor() async -> Int32 {
        if refuseRoot() {
            return 1
        }
        let settings: Settings
        switch readSettings() {
        case let .success(read):
            settings = read
        case let .failure(error):
            writeError("\(error.message)\n")
            return 1
        }
        write("\(paint(.bold, "devsite doctor"))\n")

        let node = await readNode()
        var checks = nodeSectionChecks(node)

        let caddy: FoundCaddy = switch findCaddy(settings) {
        case let .unknown(why):
            .unknown(why: why)
        case let .known(install):
            await .known(install, findStorage(install))
        }
        var peers: [PeerState] = []
        if case .answered = node {
            peers = await readPeers()
        }
        let dns = probeDnsmasq(settings, peers)
        printSetup(caddy, dns)

        var caddyChecks = await caddySectionChecks(caddy, node, settings)
        let caddyUp = caddyChecks.contains { $0.id == .caddyAdmin && !$0.isRed }
        caddyChecks += tailnetHttpsChecks(node, dns.tailscale, caddyUp: caddyUp)
        printSection("Caddy", caddyChecks)
        checks += caddyChecks

        checks += printedWhenNotEmpty("Tailscale", tailscaleChecks(dns.tailscale, peers))
        checks += printedWhenNotEmpty("dnsmasq", dns.checks)
        if case let .answered(status) = node {
            checks += printedWhenNotEmpty("Other machines", otherMachineChecks(status, peers))
        }
        checks += thisRepoChecks(node)

        let redCount = checks.count(where: \.isRed)
        write(redCount == 0
            ? "\n\(paint(.green, "Every check is green."))\n"
            : "\n\(paint(.red, "\(plural(redCount, "check", "checks")) red."))\n")
        return redCount == 0 ? 0 : 1
    }

    private func nodeSectionChecks(_ node: NodeAnswer) -> [Check] {
        var checks = nodeChecks(node)
        if case let .answered(status) = node {
            checks += tailnetListenerChecks(status.tailnetListeners ?? [])
        }
        printSection("devsite node (\(nodeAddress))", checks)
        return checks
    }

    private func caddySectionChecks(_ caddy: FoundCaddy, _ node: NodeAnswer, _ settings: Settings) async -> [Check] {
        switch caddy {
        case let .unknown(why):
            [.red(.caddyKnown, "devsite knows this machine's Caddy install", why, fix: unknownFix())]
        case let .known(install, storage):
            await caddyChecks(
                install, storage,
                cert: certTarget(node),
                runManual: settings.caddyRunManual,
                loadFix: setupPrintsJson(install, settings) ? jsonFix : nil,
            )
        }
    }

    private func otherMachineChecks(_ status: Status, _ peers: [PeerState]) -> [Check] {
        let peerPort = status.tailnetListeners?.first.map { portOf($0.address) } ?? nodePort
        return peerChecks(peers, peerPort: peerPort, osFallbackPort: osFallbackPortOf(status, peerPort: peerPort))
    }

    private func printedWhenNotEmpty(_ title: String, _ checks: [Check]) -> [Check] {
        if !checks.isEmpty {
            printSection(title, checks)
        }
        return checks
    }
}
