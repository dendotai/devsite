// The removal of devsite's part of the user's Caddy config, which `uninstall` asks about after devsite's own files: the diff and the steps (ConfigWithoutDevsite.swift says what goes), and the questions about Caddy itself, which the user may use without devsite.
import DevsiteMachine
import DevsiteSteps
import Foundation

/// The steps that remove devsite's part of the Caddy config, and the diff of the config file they change. firstBackup: Caddyfile.pre-devsite, when the setup saved one.
package struct CaddyRemovalPlan {
    let steps: [Step]
    let changes: [FileChange]
    let firstBackup: String?
}

/// nothing: the Caddy config holds nothing of devsite's. unreadable: why uninstall cannot read it.
package enum CaddyRemoval {
    case nothing
    case unreadable(String)
    case plan(CaddyRemovalPlan)

    package var isNothing: Bool {
        if case .nothing = self { true } else { false }
    }
}

extension Context {
    /// Planned before devsite's own files go, because the settings that say where Caddy's config is go with them.
    package func planCaddyRemoval(_ temps: TempFiles) async -> CaddyRemoval {
        let settings: Settings
        switch readSettings() {
        case let .success(read): settings = read
        case let .failure(error): return .unreadable(error.message)
        }
        guard case let .known(install) = findCaddy(settings) else { return .nothing }
        let manual = settings.caddyRunManual
        guard let userFile = install.config.path else {
            return await planLiveRemoval(manual: manual)
        }
        guard exists(userFile), let file = fileWithoutDevsite(install, userFile) else { return .nothing }
        let changes = file.next == file.text ? [] : [
            FileChange(rel: (userFile as NSString).lastPathComponent, abs: userFile, next: file.next, generated: nil),
        ]
        let devsiteDir = install.config.caddyfilePath == nil ? nil : install.devsiteDir
        let dirGoes = devsiteDir.map(exists) ?? false
        guard !changes.isEmpty || dirGoes else { return .nothing }
        var steps: [Step] = []
        if !changes.isEmpty {
            steps.append(Step(
                text: "delete devsite's part of \(userFile), as the diff below shows", details: file.details, fixes: [],
                action: writeConfig(
                    ConfigWrite(changes: changes, userFile: userFile, keepsOriginal: false),
                    install,
                    temps,
                ),
            ))
        }
        if dirGoes, let devsiteDir {
            steps.append(Step(
                text: "delete devsite.d: devsite's route to the devsite node and its LAN guard snippet",
                details: [devsiteDir], fixes: [],
                action: install.user == .root
                    ? .root([RootCommand(["rm", "-rf", devsiteDir])])
                    : .run { try? FileManager.default.removeItem(atPath: devsiteDir) },
            ))
        }
        // A Caddy that does not run reads the files at its next start.
        if install.running != nil {
            steps.append(reloadStep(install, userFile, manual: manual))
        }
        return .plan(CaddyRemovalPlan(steps: sortSteps(steps), changes: changes, firstBackup: file.firstBackup))
    }

    /// nil for a JSON file that does not parse.
    private func fileWithoutDevsite(_ install: KnownInstall, _ userFile: String) -> ConfigWithoutDevsite? {
        if install.config.caddyfilePath != nil {
            let text = readText(userFile) ?? ""
            let first = backups(userFile).first
            let firstBackup = exists(first) ? first : nil
            let removed = caddyfileWithoutDevsite(text, before: firstBackup.flatMap(readText))
            // `caddy reload` fails on a Caddyfile of no bytes (adapting config using caddyfile: EOF), so a file that held only devsite's lines keeps one newline.
            let next = removed.isEmpty && !text.isEmpty ? "\n" : removed
            return ConfigWithoutDevsite(text: text, next: next, details: [], firstBackup: firstBackup)
        }
        guard let file = readJsonConfig(userFile) else { return nil }
        let ops = removalOps(file.config)
        let next = ops.isEmpty ? file.text : formatLike(file.text, ops.reduce(file.config, applyOp))
        return ConfigWithoutDevsite(text: file.text, next: next, details: ops.map(\.planLine), firstBackup: nil)
    }

    private func reloadStep(_ install: KnownInstall, _ userFile: String, manual: Bool) -> Step {
        let actor = CaddyActor(install, manual: manual)
        let action = reload(install, userFile, by: actor)
        if case .user = actor {
            return Step(
                text: "reload Caddy yourself, so it stops serving devsite's route",
                details: ["\(manualNote("caddy.run")), so uninstall does not reload it"], fixes: [], action: action,
            )
        }
        return Step(text: "reload Caddy, so it stops serving devsite's route", fixes: [], action: action)
    }

    /// A Caddy with no config file holds devsite's objects only in its live config.
    private func planLiveRemoval(manual: Bool) async -> CaddyRemoval {
        guard let live = await readLiveConfig() else {
            return .unreadable("""
            Caddy's admin API at \(adminBase) does not answer, so uninstall cannot read devsite's objects in \
            Caddy's live config. Start Caddy, then run bunx devsite uninstall again.
            """)
        }
        let ops = removalOps(live)
        guard !ops.isEmpty else { return .nothing }
        guard !manual else {
            return .plan(CaddyRemovalPlan(steps: ops.map { request in
                Step(
                    text: "\(request.planLine.replacing(/^deletes/, with: "delete")) yourself",
                    details: ["\(manualNote("caddy.run")), so uninstall does not do it"], fixes: [],
                    action: .handed(shellLine(["curl", "-X", "DELETE", "\(adminBase)\(request.path)"])),
                )
            }, changes: [], firstBackup: nil))
        }
        let step = Step(
            text: "delete devsite's objects from Caddy through its admin API",
            details: ops.map(\.planLine), fixes: [],
            action: .run { [self] in try await sendOps(ops) },
        )
        return .plan(CaddyRemovalPlan(steps: [step], changes: [], firstBackup: nil))
    }

    /// Prints the steps and the diff; nothing when uninstall has no plan for the config.
    package func printCaddyRemoval(_ removal: CaddyRemoval, _ temps: TempFiles) throws {
        if case let .plan(plan) = removal {
            try printRemoval(plan, temps)
        }
    }

    private func printRemoval(_ removal: CaddyRemovalPlan, _ temps: TempFiles) throws {
        printSteps("Your Caddy config", removal.steps)
        guard !removal.changes.isEmpty else { return }
        try printDiff(removal.changes, temps)
    }

    /// Asks, then removes; false when uninstall could not read the Caddy config.
    package func removeCaddyConfig(
        _ removal: CaddyRemoval, _ temps: TempFiles, _ terminal: Int32,
    ) async throws -> Bool {
        switch removal {
        case .nothing:
            return true
        case let .unreadable(why):
            writeError("\n\(why)\nuninstall leaves your Caddy config as it is.\n")
            return false
        case let .plan(plan):
            try await askToRemove(plan, temps, terminal)
            return true
        }
    }

    private func askToRemove(_ removal: CaddyRemovalPlan, _ temps: TempFiles, _ terminal: Int32) async throws {
        try printRemoval(removal, temps)
        if confirm("\n\(paint(.bold, "Remove devsite's part of your Caddy config?"))", defaultYes: true,
                   terminal: terminal)
        {
            try await runRemoval(removal.steps)
            printNextSteps(removal.steps)
            write(removal.steps.contains { $0.handedLine != nil }
                ? "\nDo the next steps above to remove devsite's part of your Caddy config.\n"
                : "\n\(paint(.green, "devsite's part of your Caddy config is removed."))\n")
        } else {
            write("Your Caddy config stays as it is.\n")
        }
        if let first = removal.firstBackup {
            write("""
            \(paint(.dim, """
            \(first) holds your Caddyfile from before devsite's first run. uninstall does not restore it, \
            because that would undo your later edits: copy any default_bind line init deleted back from it.
            """))\n
            """)
        }
    }
}

extension Context {
    /// The trust of Caddy's CA, its Homebrew service, and its formula. caddy.run manual hands every action on the Caddy process to the user, so uninstall asks nothing about its service.
    package func caddyItems(_ temps: TempFiles) async -> [SharedItem] {
        let settings = try? readSettings().get()
        let install: KnownInstall? = settings.flatMap {
            if case let .known(install) = findCaddy($0) { install } else { nil }
        }
        var items: [SharedItem?] = []
        if let install {
            await items.append(trustItem(install, temps))
        }
        let formula = formulaItem("caddy", name: "Caddy")
        if formula != nil, settings?.caddyRunManual != true, caddyBrewService(env)?.loaded == true {
            items.append(serviceItem(asRoot: install?.user == .root))
        }
        return (items + [formula]).compactMap(\.self)
    }

    private func serviceItem(asRoot: Bool) -> SharedItem {
        let stop = ["brew", "services", "stop", "caddy"]
        return SharedItem(
            heading: "Caddy's Homebrew service",
            details: ["It starts Caddy at login. Your own Caddy sites may need it."],
            question: "Stop Caddy's Homebrew service (brew services stop caddy)?",
            defaultYes: false,
            done: "Caddy's Homebrew service is stopped.",
            kept: "Caddy's Homebrew service stays.",
            run: asRoot ? inTerminalAsRoot(stop) : inTerminal(stop),
        )
    }
}
