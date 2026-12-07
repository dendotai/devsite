// `devsite uninstall`'s part for the user's Caddy config: the diff and the steps that delete devsite's part of it (CaddyRemoval.swift), asked about after devsite's own files.
import Foundation

/// The user's config file as it is and without devsite's part. details: the objects a JSON file loses, for the plan. firstBackup: Caddyfile.pre-devsite, when the setup saved one.
struct ConfigWithoutDevsite {
    let text: String
    let next: String
    let details: [String]
    let firstBackup: String?
}

extension Context {
    /// Planned before devsite's own files go, because the settings that say where Caddy's config is go with them.
    func planCaddyRemoval(_ temps: TempFiles) async -> CaddyRemovalPlan {
        let settings: Settings
        switch readSettings(self) {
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
        let asRoot = install.user == .root
        var steps: [Step] = []
        if !changes.isEmpty {
            steps.append(writeStep(userFile, file, asRoot: asRoot, temps))
        }
        if dirGoes, let devsiteDir {
            steps.append(Step(
                text: "delete devsite.d: devsite's route to the devsite node and its LAN guard snippet",
                details: [devsiteDir], repair: nil,
                action: asRoot
                    ? .root([RootCommand(["rm", "-rf", devsiteDir])])
                    : .run { try? FileManager.default.removeItem(atPath: devsiteDir) },
            ))
        }
        // A Caddy that does not run reads the files at its next start.
        if install.running != nil {
            steps.append(reloadStep(reloadCommand(install, userFile), manual: manual, asRoot: asRoot))
        }
        return .plan(CaddyRemoval(steps: sortSteps(steps), changes: changes, firstBackup: file.firstBackup))
    }

    /// nil for a JSON file that does not parse.
    private func fileWithoutDevsite(_ install: KnownInstall, _ userFile: String) -> ConfigWithoutDevsite? {
        if install.config.caddyfilePath != nil {
            let text = readText(userFile) ?? ""
            let first = backups(userFile).first
            let firstBackup = exists(first) ? first : nil
            return ConfigWithoutDevsite(
                text: text, next: caddyfileWithoutDevsite(text, before: firstBackup.flatMap(readText)), details: [],
                firstBackup: firstBackup,
            )
        }
        guard let file = readJsonConfig(userFile) else { return nil }
        let ops = removalOps(file.config)
        let next = ops.isEmpty ? file.text : formatLike(file.text, ops.reduce(file.config, applyOp))
        return ConfigWithoutDevsite(text: file.text, next: next, details: ops.map(\.planLine), firstBackup: nil)
    }

    /// The user's file is copied to its .bak first; a root Caddy's file is root-owned, so the copy and the write join the sudo call.
    private func writeStep(
        _ userFile: String, _ file: ConfigWithoutDevsite,
        asRoot: Bool, _ temps: TempFiles,
    ) -> Step {
        let last = backups(userFile).last
        let next = file.next
        return Step(
            text: "delete devsite's part of \(userFile), as the diff below shows", details: file.details, repair: nil,
            action: asRoot
                ? .root([RootCommand(["cp", userFile, last]), RootCommand(["cp", temps.write(next), userFile])])
                : .run {
                    do {
                        try Data(contentsOf: URL(fileURLWithPath: userFile)).write(to: URL(fileURLWithPath: last))
                        try Data(next.utf8).write(to: URL(fileURLWithPath: userFile))
                    } catch {
                        throw StepFailure("could not write \(userFile): \(error.localizedDescription)")
                    }
                },
        )
    }

    private func reloadStep(_ reload: [String], manual: Bool, asRoot: Bool) -> Step {
        let text = "reload Caddy, so it stops serving devsite's route"
        if manual {
            return Step(
                text: "reload Caddy yourself, so it stops serving devsite's route",
                details: ["\(manualNote("caddy.run")), so uninstall does not reload it"], repair: nil,
                action: .handed(shellLine(reload)),
            )
        }
        if asRoot {
            return Step(text: text, repair: nil, action: .root([RootCommand(reload)]))
        }
        return Step(text: text, repair: nil, action: .run { [self] in
            guard runInTerminal(reload[0], Array(reload.dropFirst())) == 0 else {
                throw StepFailure("`\(shellLine(reload))` failed")
            }
        })
    }

    /// A Caddy with no config file holds devsite's objects only in its live config.
    private func planLiveRemoval(manual: Bool) async -> CaddyRemovalPlan {
        guard let live = await readLiveConfig() else {
            return .unreadable("""
            Caddy's admin API at \(adminBase) does not answer, so uninstall cannot read devsite's objects in \
            Caddy's live config. Start Caddy, then run bunx devsite uninstall again.
            """)
        }
        let ops = removalOps(live)
        guard !ops.isEmpty else { return .nothing }
        guard !manual else {
            return .plan(CaddyRemoval(steps: ops.map { request in
                Step(
                    text: "\(request.planLine.replacing(/^deletes/, with: "delete")) yourself",
                    details: ["\(manualNote("caddy.run")), so uninstall does not do it"], repair: nil,
                    action: .handed(shellLine(["curl", "-X", "DELETE", "\(adminBase)\(request.path)"])),
                )
            }, changes: [], firstBackup: nil))
        }
        let step = Step(
            text: "delete devsite's objects from Caddy through its admin API",
            details: ops.map(\.planLine), repair: nil,
            action: .run { [self] in try await sendOps(ops) },
        )
        return .plan(CaddyRemoval(steps: [step], changes: [], firstBackup: nil))
    }

    func printCaddyRemoval(_ removal: CaddyRemoval, _ temps: TempFiles) throws {
        printSteps("Your Caddy config", removal.steps)
        guard !removal.changes.isEmpty else { return }
        let diff = try removal.changes.map { try unifiedDiff($0, temps) }.joined()
        write("\n\(paint(.bold, "The diff"))\n\n\(paintDiff(diff))\n")
    }

    func removeCaddyConfig(_ removal: CaddyRemoval, _ temps: TempFiles, _ terminal: Int32) async throws {
        try printCaddyRemoval(removal, temps)
        if confirm("\n\(paint(.bold, "Remove devsite's part of your Caddy config?"))", defaultYes: true,
                   terminal: terminal)
        {
            _ = try await runSteps(removal.steps) {}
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
