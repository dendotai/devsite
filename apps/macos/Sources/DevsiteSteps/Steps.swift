// The setup's plan and run: the steps, one y for all of them, and one sudo password for every root step, with each root step run on its own so a failed one leaves the ones after it to run (#122).
import DevsiteMachine
import Foundation

/// A command of the one sudo call: a program and its arguments; shown: the line the run prints in place of the command, for one too long to read.
package struct RootCommand {
    package let args: [String]
    package let shown: String?

    package init(_ args: [String]) {
        self.init(args, shown: nil)
    }

    package init(_ args: [String], shown: String?) {
        self.args = args
        self.shown = shown
    }
}

package enum StepAction {
    /// Runs as the user before the root steps; a failure stops the run, because a later step can need what it does.
    case run(() async throws -> Void)
    /// Joins the run's one sudo call: each command run in a chain.
    case root([RootCommand])
    /// Runs as the user after the sudo call, so a root step can still use what it deletes.
    case afterRoot(() async throws -> Void)
    /// Runs after the sudo call and asks its own questions, so it needs no y: a value only the user has, typed at a prompt.
    case manual(() async throws -> Void)
    /// Printed under Next steps in place of a run, because a setting handed this change to the user: a command, or what must be true when devsite cannot know the command.
    case handed(String)
}

/// fixes: the checks this step turns green, so one still red after the run names the step. planNote: printed after the text in the plan only, where it points at what the plan prints below it.
package struct Step {
    package let text: String
    package var planNote: String?
    package let details: [String]
    package let fixes: Set<CheckId>
    package let action: StepAction

    package init(text: String, fixes: Set<CheckId>, action: StepAction) {
        self.init(text: text, details: [], fixes: fixes, action: action)
    }

    package init(text: String, details: [String], fixes: Set<CheckId>, action: StepAction) {
        self.text = text
        self.details = details
        self.fixes = fixes
        self.action = action
    }

    package var isRoot: Bool {
        if case .root = action {
            return true
        }
        return false
    }

    package var isManual: Bool {
        if case .manual = action {
            return true
        }
        return false
    }

    package var handedLine: String? {
        if case let .handed(line) = action {
            return line
        }
        return nil
    }
}

/// The message a step that stops the run prints.
package struct StepFailure: Error {
    package let message: String

    package init(_ message: String) {
        self.message = message
    }
}

/// One root step of uninstall. files: what it removes, which the plan names.
package struct RootRemoval {
    package let text: String
    package var files: [String]
    package var commands: [RootCommand]

    package init(text: String, files: [String], commands: [RootCommand]) {
        self.text = text
        self.files = files
        self.commands = commands
    }
}

/// The directory of devsite's root-owned files, which a root step makes before it writes there.
package func makeRootFilesDir(_ env: [String: String]) -> RootCommand {
    RootCommand(["install", "-d", "-m", "755", rootFilesDir(env)])
}

package func shellQuote(_ arg: String) -> String {
    arg.wholeMatch(of: /[\w@%+=:,.\/-]+/) == nil ? "'\(arg.replacingOccurrences(of: "'", with: "'\\''"))'" : arg
}

/// A command as the shell runs it and as the plan prints it.
package func shellLine(_ command: [String]) -> String {
    command.map(shellQuote).joined(separator: " ")
}

/// The order the steps run in, so the plan numbers them the same way: the user's steps, the root steps, the manual steps, then the steps handed to the user.
package func sortSteps(_ steps: [Step]) -> [Step] {
    func rank(_ step: Step) -> Int {
        switch step.action {
        case .run: 0
        case .root: 1
        case .afterRoot: 2
        case .manual: 3
        case .handed: 4
        }
    }
    return steps.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
}

/// A step heading sits two spaces in, and what the step shows under it five.
private let stepIndent = "  "
private let detailIndent = "     "

/// The script of the one sudo call: each step's commands in a chain, and each step after a failed one still runs; the script fails when any step failed.
package func rootScript(_ steps: [[[String]]]) -> String {
    let parts = steps.map { commands in "{ \(commands.map(shellLine).joined(separator: " && ")); } || failed=1" }
    return (parts + ["exit ${failed:-0}"]).joined(separator: "; ")
}

package extension Context {
    private func stepLine(_ step: Step, _ index: Int, _ total: Int, inPlan: Bool) -> String {
        let tag = switch step.action {
        case .root: "  \(paint(.yellow, "[sudo]"))"
        case .manual: "  \(paint(.cyan, "[manual]"))"
        case .run, .afterRoot, .handed: ""
        }
        let note = inPlan ? step.planNote ?? "" : ""
        return "\(paint(.bold, "Step \(index + 1) of \(total):")) \(step.text)\(note)\(tag)"
    }

    func printSteps(_ heading: String, _ steps: [Step]) {
        write("\n\(paint(.bold, heading))\n")
        for (index, step) in steps.enumerated() {
            write("\(stepIndent)\(stepLine(step, index, steps.count, inPlan: true))\n")
            for detail in step.details {
                write("\(detailIndent)\(paint(.dim, detail))\n")
            }
        }
    }

    /// Returns false when a root step failed; a failed user step throws. A step handed to the user does not run. afterRoot: runs between the sudo call and the manual steps, so a manual step can use what a root step starts.
    func runSteps(_ steps: [Step], afterRoot: () async -> Void) async throws -> Bool {
        var rootCommands: [[[String]]] = []
        var rootLines: [String] = []
        for (index, step) in steps.enumerated() {
            switch step.action {
            case let .run(body):
                write("\n\(stepIndent)\(stepLine(step, index, steps.count, inPlan: false))\n")
                try await body()
            case let .root(commands):
                rootCommands.append(commands.map(\.args))
                rootLines.append("\(stepIndent)\(stepLine(step, index, steps.count, inPlan: false))")
                rootLines += commands.map { "\(detailIndent)\($0.shown ?? "sudo \(shellLine($0.args))")" }
            case .afterRoot, .manual, .handed:
                continue
            }
        }
        var succeeded = true
        if !rootCommands.isEmpty {
            write("\n\(rootLines.joined(separator: "\n"))\n")
            succeeded = runAsRoot(rootCommands)
        }
        await afterRoot()
        // A step after a failed sudo call would remove what the root steps still need, as the secret uninstall deletes last.
        for (index, step) in steps.enumerated() where succeeded {
            guard case let .afterRoot(body) = step.action else { continue }
            write("\n\(stepIndent)\(stepLine(step, index, steps.count, inPlan: false))\n")
            try await body()
        }
        for (index, step) in steps.enumerated() {
            guard case let .manual(body) = step.action else { continue }
            write("\n\(stepIndent)\(stepLine(step, index, steps.count, inPlan: false))\n")
            for detail in step.details {
                write("\(detailIndent)\(detail)\n")
            }
            try await body()
        }
        return succeeded
    }

    /// One sudo call that runs each step's commands; true when every step succeeded. sudo prints its prompt only when it asks; the blank line sets it apart from the steps above.
    func runAsRoot(_ steps: [[[String]]]) -> Bool {
        runInTerminal("sudo", ["-p", "\n  Password for sudo (%u): ", "sh", "-c", rootScript(steps)]) == 0
    }

    /// The steps handed to the user, after what the run did, so none reads as a step that ran; each one's details (a route it drops) come before its command.
    func printNextSteps(_ steps: [Step]) {
        let handed = steps.enumerated().compactMap { index, step in step.handedLine.map { (index, step, $0) } }
        guard !handed.isEmpty else { return }
        write("\n\(paint(.bold, "Next steps"))\n")
        for (index, step, line) in handed {
            write("\(stepIndent)\(stepLine(step, index, steps.count, inPlan: false))\n")
            for detail in step.details {
                write("\(detailIndent)\(paint(.dim, detail))\n")
            }
            write("\(detailIndent)\(line)\n")
        }
    }
}
