// `devsite uninstall`: removes what the setup wrote on this machine (ADR 0007), then asks before it changes the Caddy config or a thing the user or other machines also use. `bunx devsite uninstall` runs it.
import DevsiteCaddy
import DevsiteSteps

/// Prints to the process's stdout and stderr; 1 when it stopped, a change failed, or it could not read the Caddy config.
package func uninstallCommand(env: [String: String], cwd: String) async -> Int32 {
    await Context(env: env, cwd: cwd).uninstall()
}

extension Context {
    func uninstall() async -> Int32 {
        if refuseRoot("uninstall", sudoNote: "it calls sudo itself for the steps that need it",
                      rerun: "bunx devsite uninstall")
        {
            return 1
        }
        let temps = TempFiles(dir: tempDir)
        defer { temps.removeAll() }
        do {
            return try await runUninstall(temps)
        } catch {
            writeFailure(error)
            return 1
        }
    }

    private func runUninstall(_ temps: TempFiles) async throws -> Int32 {
        write("\(paint(.bold, "devsite uninstall"))\n")
        let steps = planRemoval()
        let caddy = await planCaddyRemoval(temps)
        let terminal = askTerminal(stdinPiped: false)
        if steps.isEmpty, caddy.isNothing {
            return await uninstallWithNothingLeft(temps, terminal)
        }
        guard let terminal else {
            try printPlanWithNoTerminal(steps, caddy, temps)
            return 1
        }
        let shared = await planShared(temps)
        var routeOk = true
        if !steps.isEmpty {
            guard let asked = try await removeOwnFiles(steps, shared, terminal) else { return 1 }
            routeOk = asked
        }
        let caddyOk = try await removeCaddyConfig(caddy, temps, terminal)
        let asked = await askShared(shared, terminal)
        return asked && routeOk && caddyOk ? 0 : 1
    }

    /// A machine with nothing of devsite's left still gets the questions about what devsite may have installed, so a second run can remove them.
    private func uninstallWithNothingLeft(_ temps: TempFiles, _ terminal: Int32?) async -> Int32 {
        let nothing = "\n\(paint(.green, "Nothing to remove: devsite has no files on this machine."))\n"
        guard let terminal else {
            write(nothing)
            return 0
        }
        let shared = await planShared(temps)
        guard !shared.items.isEmpty || shared.route?.note != nil else {
            write(nothing)
            return 0
        }
        write("\n\(paint(.green, "devsite has no files on this machine."))\n")
        return await askShared(shared, terminal) ? 0 : 1
    }

    private func printPlanWithNoTerminal(_ steps: [Step], _ caddy: CaddyRemoval, _ temps: TempFiles) throws {
        if !steps.isEmpty {
            printSteps("Plan", steps)
        }
        try printCaddyRemoval(caddy, temps)
        writeError("""
        stdin is not a TTY — cannot ask for confirmation; nothing changed. \
        Run `bunx devsite uninstall` in a terminal.\n
        """)
    }

    /// nil when the user answered n; else whether the route question's change, when asked, succeeded.
    private func removeOwnFiles(_ steps: [Step], _ shared: SharedPlan, _ terminal: Int32) async throws -> Bool? {
        printSteps("Plan", steps)
        guard confirm("\n\(paint(.bold, "Remove devsite from this machine?"))", defaultYes: true, terminal: terminal)
        else {
            writeError("Stopped — nothing changed.\n")
            return nil
        }
        let routeOk = if let item = shared.route?.item {
            await askItem(item, terminal)
        } else {
            true
        }
        try await runRemoval(steps)
        printNextSteps(steps)
        write("\n\(paint(.green, "devsite's own files are removed from this machine."))\n")
        return routeOk
    }

    /// True when every change the user said yes to ran.
    private func askShared(_ plan: SharedPlan, _ terminal: Int32) async -> Bool {
        var succeeded = true
        if let note = plan.route?.note {
            write("\n\(paint(.dim, note))\n")
        }
        for item in plan.items {
            succeeded = await askItem(item, terminal) && succeeded
        }
        if plan.route != nil {
            printOauthClientNote()
        }
        return succeeded
    }
}
