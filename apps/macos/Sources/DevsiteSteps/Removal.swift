// What the removals of `uninstall` share: the run of their steps, and the questions about things the user or other machines also use, which a module asks about its own thing.
import DevsiteMachine

/// One question about a thing the user or other machines also use. The question carries no [Y/n]: the prompt adds it from defaultYes.
package struct SharedItem {
    let heading: String
    let details: [String]
    let question: String
    let defaultYes: Bool
    let done: String
    let kept: String
    let run: () async throws -> Void

    package init(
        heading: String, details: [String], question: String, defaultYes: Bool, done: String, kept: String,
        run: @escaping () async throws -> Void,
    ) {
        self.heading = heading
        self.details = details
        self.question = question
        self.defaultYes = defaultYes
        self.done = done
        self.kept = kept
        self.run = run
    }
}

package extension Context {
    /// A failed sudo call leaves root files in place, so uninstall stops before it reports them removed.
    func runRemoval(_ steps: [Step]) async throws {
        guard try await runSteps(steps, afterRoot: {}) else {
            throw StepFailure("\ndevsite uninstall stopped: the sudo call failed. Run `bunx devsite uninstall` again.")
        }
    }

    /// A step's failure prints its own message; any other error prints as Swift describes it.
    func writeFailure(_ error: Error) {
        writeError("\((error as? StepFailure)?.message ?? String(describing: error))\n")
    }

    /// Runs the command where the user sees it; a failure throws the command's line.
    func inTerminal(_ command: [String]) -> () async throws -> Void {
        { [self] in
            guard runInTerminal(command[0], Array(command.dropFirst())) == 0 else {
                throw StepFailure("`\(shellLine(command))` failed")
            }
        }
    }

    /// sudo prints no command, so the run prints it first.
    func inTerminalAsRoot(_ command: [String]) -> () async throws -> Void {
        { [self] in
            write("  sudo \(shellLine(command))\n")
            guard runAsRoot([[command]]) else { throw StepFailure("`sudo \(shellLine(command))` failed") }
        }
    }

    /// devsite does not record whether it installed a formula, so it stays unless the user answers y. nil when Homebrew has none.
    func formulaItem(_ formula: String, name: String) -> SharedItem? {
        guard let prefix = brewPrefix(env), exists("\(prefix)/opt/\(formula)") else { return nil }
        return SharedItem(
            heading: "\(name) from Homebrew",
            details: ["devsite does not record whether it installed it. Other tools of yours may use it."],
            question: "Uninstall \(name) (brew uninstall \(formula))?",
            defaultYes: false,
            done: "\(name) is uninstalled.",
            kept: "\(name) stays.",
            run: inTerminal(["brew", "uninstall", formula]),
        )
    }

    /// False when the user said yes and the change failed.
    func askItem(_ item: SharedItem, _ terminal: Int32) async -> Bool {
        write("\n\(paint(.bold, item.heading))\n")
        for detail in item.details {
            write("  \(paint(.dim, detail))\n")
        }
        guard confirm(paint(.bold, item.question), defaultYes: item.defaultYes, terminal: terminal) else {
            write("\(item.kept)\n")
            return true
        }
        do {
            try await item.run()
            write("\(paint(.green, item.done))\n")
            return true
        } catch {
            writeFailure(error)
            return false
        }
    }
}
