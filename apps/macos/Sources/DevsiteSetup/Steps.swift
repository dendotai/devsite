// The setup's plan and run: the steps, one y for all of them, and one sudo password for every root step, with each root step run on its own so a failed one leaves the ones after it to run (#122).
import Foundation

enum StepAction {
    /// Runs as the user before the root steps; a failure stops the run, because a later step can need what it does.
    case run(() async throws -> Void)
    /// Joins the run's one sudo call: each command a program and its arguments, run in a chain.
    case root([[String]])
}

/// repair: the red check this step fixes, so a check still red after the run names the step.
struct Step {
    let text: String
    let repair: Repair?
    let action: StepAction

    var isRoot: Bool {
        if case .root = action {
            return true
        }
        return false
    }
}

/// The message a step that stops the run prints.
struct StepFailure: Error {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

func shellQuote(_ arg: String) -> String {
    arg.wholeMatch(of: /[\w@%+=:,.\/-]+/) == nil ? "'\(arg.replacingOccurrences(of: "'", with: "'\\''"))'" : arg
}

/// A command as the shell runs it and as the plan prints it.
func shellLine(_ command: [String]) -> String {
    command.map(shellQuote).joined(separator: " ")
}

/// The order the steps run in, so the plan numbers them the same way.
func sortSteps(_ steps: [Step]) -> [Step] {
    steps.filter { !$0.isRoot } + steps.filter(\.isRoot)
}

/// The script of the one sudo call: each step's commands in a chain, and each step after a failed one still runs; the script fails when any step failed.
func rootScript(_ steps: [[[String]]]) -> String {
    let parts = steps.map { commands in "{ \(commands.map(shellLine).joined(separator: " && ")); } || failed=1" }
    return (parts + ["exit ${failed:-0}"]).joined(separator: "; ")
}

extension Context {
    func stepLine(_ step: Step, _ index: Int, _ total: Int) -> String {
        let tag = step.isRoot ? "  \(paint(.yellow, "[sudo]"))" : ""
        return "\(paint(.bold, "Step \(index + 1) of \(total):")) \(step.text)\(tag)"
    }

    func printSteps(_ heading: String, _ steps: [Step]) {
        write("\n\(paint(.bold, heading))\n")
        for (index, step) in steps.enumerated() {
            write("  \(stepLine(step, index, steps.count))\n")
        }
    }

    /// Returns false when a root step failed; a failed user step throws.
    func runSteps(_ steps: [Step]) async throws -> Bool {
        var rootCommands: [[[String]]] = []
        var rootLines: [String] = []
        for (index, step) in steps.enumerated() {
            switch step.action {
            case let .run(body):
                write("\n\(stepLine(step, index, steps.count))\n")
                try await body()
            case let .root(commands):
                rootCommands.append(commands)
                rootLines.append(stepLine(step, index, steps.count))
                rootLines += commands.map { "  sudo \(shellLine($0))" }
            }
        }
        guard !rootCommands.isEmpty else { return true }
        write("\n\(rootLines.joined(separator: "\n"))\n")
        // sudo prints its prompt only when it asks; the blank line sets it apart from the steps above.
        let status = runInTerminal(
            "sudo", ["-p", "\n  Password for sudo (%u): ", "sh", "-c", rootScript(rootCommands)],
        )
        return status == 0
    }
}
