// The setup's plan for Caddy's config: the files it writes (the user's Caddyfile or JSON config, and devsite.d), and the admin API requests for a Caddy with no config file. A Caddyfile with a default_bind the guard cannot replace stops the setup before it prints anything.
import DevsiteMachine
import DevsiteSteps
import Foundation

/// What the setup does to the Caddy it found. userFile: the config file of the user's that the setup edits and loads, a Caddyfile or a JSON file; nil for a Caddy with no file.
package struct CaddyPlan {
    let install: KnownInstall
    let storage: Storage
    /// The caddy.run setting hands every action on the Caddy process to the user (ADR 0004).
    let manual: Bool
    /// `--ca -` read a root, and the import of one the storage does not hold yet.
    var rootPiped = false
    var caImport: CaImport?
    package var changes: [FileChange] = []
    var userFile: String?
    var caddyfile: String?
    /// The admin API requests that put devsite's objects into a Caddy with no config file.
    var adminOps: [AdminOp] = []
    /// Why a restart of that Caddy drops what the requests add; nil when it keeps it.
    var restartNote: String?
    var removedBinds: [String] = []
    var guardedSites: [String] = []
    var printsJson = false
    /// The JSON config as the write leaves it, for the routes a load drops.
    var nextJson: Json?
    /// One line per live route the load drops.
    var dropped: [String] = []

    /// What --dry-run prints for a plan that changes no file.
    package var upToDateNote: String {
        if let caddyfile {
            return "\(caddyfile) and devsite.d are already up to date"
        }
        return userFile.map { "\($0) is already up to date" } ?? "no file"
    }
}

/// The fix of a check a load would fix, for a Caddy that the setup prints devsite's JSON for below its checks.
let jsonFixInSetup = "add the JSON below to your Caddy config, then run `bunx devsite doctor`"

extension Context {
    /// nil for a Caddy devsite does not know. root: what `--ca -` read. Stops with the message that names the way on, for a default_bind the setup cannot replace with the guard and for a root it cannot import.
    package func planCaddy(
        _ caddy: FoundCaddy, _ settings: Settings, importing root: CaRoot?,
    ) async throws -> CaddyPlan? {
        guard case let .known(install, storage) = caddy else {
            guard root == nil else {
                throw StopError("""
                devsite does not know this machine's Caddy install, so init --ca has no storage to import into; \
                nothing changed.
                """)
            }
            return nil
        }
        var plan = try await planConfig(install, storage, settings)
        if let root {
            plan.rootPiped = true
            plan.caImport = try planCaImport(root, plan)
        }
        return plan
    }

    private func planConfig(
        _ install: KnownInstall, _ storage: Storage, _ settings: Settings,
    ) async throws -> CaddyPlan {
        var plan = CaddyPlan(install: install, storage: storage, manual: settings.caddyRunManual)
        if let path = install.config.caddyfilePath {
            try planCaddyfileWrites(&plan, path, install, storage)
        }
        // A Caddy with no Caddyfile takes devsite's objects into its JSON file, or through its admin API when it has no file.
        plan.printsJson = setupPrintsJson(install, settings)
        if case let .json(path) = install.config, let file = readJsonConfig(path) {
            plan.userFile = path
            plan.nextJson = file.config
            if !plan.printsJson {
                let requests = try planOps(file.config, devsiteObjects(adaptDevsite(page: nodeDownPage)))
                if !requests.isEmpty {
                    let next = requests.reduce(file.config, applyOp)
                    plan.nextJson = next
                    plan.changes.append(FileChange(
                        rel: (path as NSString).lastPathComponent, abs: path, next: formatLike(file.text, next),
                        generated: nil,
                    ))
                }
            }
        } else if case .api = install.config, !plan.printsJson {
            let objects = try devsiteObjects(adaptDevsite(page: nodeDownPage))
            if let live = await readLiveConfig() {
                plan.adminOps = planOps(live, objects)
                plan.restartNote = plan.adminOps.isEmpty ? nil : restartNote(install, live)
            }
        }
        plan.changes.sort { $0.rel.localizedCompare($1.rel) == .orderedAscending }
        return plan
    }

    /// The Caddyfile's edit and devsite.d, which only a Caddyfile imports.
    private func planCaddyfileWrites(
        _ plan: inout CaddyPlan, _ path: String, _ install: KnownInstall, _ storage: Storage,
    ) throws(StopError) {
        plan.caddyfile = path
        plan.userFile = path
        let existing = readText(path) ?? ""
        var text = existing
        let binds = defaultBinds(existing)
        // A root Caddy can listen on the default_bind addresses, so the line stays.
        let dropBinds = !binds.isEmpty && install.user == .user
        if dropBinds {
            let sites = unguardedSites(existing)
            if !sites.isEmpty, !bindsGuardAllows(binds) || sites.contains(where: { $0.line == nil }) {
                throw StopError(defaultBindStop(binds, sites))
            }
            text = addGuardImports(existing, sites)
            plan.guardedSites = sites.map(\.address)
        }
        let edit = planCaddyfile(text, pinRoot: storage.fromConfig ? nil : storage.root, dropBinds: dropBinds)
        plan.removedBinds = edit.removedBinds
        if edit.next != existing {
            plan.changes.append(FileChange(
                rel: (path as NSString).lastPathComponent, abs: path, next: edit.next, generated: nil,
            ))
        }
        let files = try [
            (guardFile, renderGuardFile(), nil),
            (nodeRouteFile, renderNodeRoute(page: nodeDownPage), "devsite's route to the devsite node"),
        ]
        for (name, content, generated) in files where readText("\(install.devsiteDir)/\(name)") != content {
            plan.changes.append(FileChange(
                rel: "devsite.d/\(name)", abs: "\(install.devsiteDir)/\(name)", next: content, generated: generated,
            ))
        }
    }

    /// Caddy saves each config pushed to its admin API to autosave.json, and only `caddy run --resume` loads that file at start.
    private func restartNote(_ install: KnownInstall, _ live: Json) -> String? {
        if case .bool(false) = live.value(at: ["admin", "config", "persist"]) {
            return """
            Caddy's config turns admin.config.persist off: a restart drops devsite's route; \
            run bunx devsite init after each restart.
            """
        }
        if install.running?.resume != true {
            return """
            Caddy runs with no --config and no --resume: a restart drops devsite's route; \
            start Caddy with --resume, or run bunx devsite init after each restart.
            """
        }
        return nil
    }

    /// devsite's files as Caddy's adapter makes them into JSON: one server for the route and its error route, one TLS policy for its `issuer internal`, and the ask from the global block. page nil answers one line of text in place of the "node not running" page.
    private func adaptDevsite(page: String?) throws -> Json {
        let files = try [
            (["{"] + askLines() + ["}"]).joined(separator: "\n"),
            renderGuardFile(),
            renderNodeRoute(page: page),
        ]
        let temps = TempFiles(dir: tempDir)
        defer { temps.removeAll() }
        let adapted = exec(
            "caddy",
            ["adapt", "--config", temps.write(files.joined(separator: "\n")), "--adapter", "caddyfile"],
            seconds: TimeLimit.slow,
        )
        guard adapted.status == 0, let json = Json.parse(adapted.out) else {
            throw StopError("`caddy adapt` could not adapt devsite's route")
        }
        return json
    }

    /// The JSON the setup prints for a Caddy it cannot put devsite's objects into, until that Caddy has the route, so a set-up machine prints nothing. checks: as read before the run.
    package func jsonToAdd(_ plan: CaddyPlan, _ checks: [Check]) throws -> String {
        let routeMissing = checks.contains { $0.needsStep(in: .caddyLoad) }
        return plan.printsJson && (!plan.changes.isEmpty || routeMissing) ? try adaptedJson() : ""
    }

    /// The page is one line of text, because the "node not running" page would add several KB to the printout.
    private func adaptedJson() throws -> String {
        let config = try adaptDevsite(page: nil)
        func block(_ value: Json?) -> String {
            (value ?? .null).stringify(indent: "  ").split(separator: "\n", omittingEmptySubsequences: false)
                .map { "    \($0)" }.joined(separator: "\n")
        }
        return [
            "",
            "Add devsite's route to your Caddy config, as JSON, then run `bunx devsite doctor`:",
            "  apps.http.servers — the routes go into your server that listens on :443:",
            block(config.value(at: ["apps", "http", "servers"])),
            "  apps.tls.automation.policies — append these policies:",
            block(config.value(at: ["apps", "tls", "automation", "policies"])),
            "  apps.tls.automation.on_demand — set it to:",
            block(config.value(at: ["apps", "tls", "automation", "on_demand"])),
            "",
        ].joined(separator: "\n")
    }

    var keepBindsWithRoot: String {
        "set caddy.user to \"root\" in \(settingsFile); init then keeps default_bind"
    }

    /// The setup reaches this only when it cannot add the guard itself: a bind address the guard would cut off, or an entry with no block to add the import to.
    private func defaultBindStop(_ binds: [String], _ sites: [UnguardedSite]) -> String {
        var ways: [String] = []
        if bindsGuardAllows(binds) {
            ways.append("""
              - add `import devsite-guard` to each of those site blocks, and for an import, to the site blocks of the \
            files it pulls in: init then deletes default_bind, and devsite's LAN guard keeps the LAN out of your sites
            """)
        }
        ways.append("  - run Caddy as root: \(keepBindsWithRoot)")
        return (["Your Caddyfile has a default_bind line and site blocks of your own:"]
            + binds.map { "  \($0)" } + sites.map { "  \($0.address)" } + [
                """
                Caddy cannot run as you with default_bind, and deleting the line would open your sites to the LAN. \
                init changed nothing.
                """,
                "To go on, do \(ways.count == 1 ? "this" : "one of these"), then run `bunx devsite init` again:",
            ] + ways).joined(separator: "\n")
    }
}
