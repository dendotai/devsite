// What a check is, and how `doctor` and the setup print a list of them. The module that reads a thing declares its checks' ids beside them.
import DevsiteMachine

package let initFix = "run `bunx devsite init`"

/// Names a check apart from its text, so a reworded check is still the same one to the steps that fix it and to the list of steps shown after an update. Checks of one kind over several things (each listener, each other machine) share an id.
package struct CheckId: Hashable {
    package let text: String

    package init(_ text: String) {
        self.text = text
    }
}

package enum CheckState {
    case green
    case red(fix: String)
    case skipped
}

package extension Set<CheckId> {
    func contains(anyOf ids: Set<CheckId>) -> Bool {
        !isDisjoint(with: ids)
    }
}

/// hasStep: a setup step changes what this check reads. A red one gets that step in the plan; a green or skipped one waits on it while the step is the user's to do.
package struct Check {
    package let id: CheckId
    package var state: CheckState
    package let label: String
    package var detail: String?
    package var hasStep: Bool

    package static func green(_ id: CheckId, _ label: String) -> Check {
        green(id, label, nil, hasStep: false)
    }

    package static func green(_ id: CheckId, _ label: String, _ detail: String?) -> Check {
        green(id, label, detail, hasStep: false)
    }

    package static func green(_ id: CheckId, _ label: String, hasStep: Bool) -> Check {
        green(id, label, nil, hasStep: hasStep)
    }

    package static func green(_ id: CheckId, _ label: String, _ detail: String?, hasStep: Bool) -> Check {
        Check(id: id, state: .green, label: label, detail: detail, hasStep: hasStep)
    }

    package static func red(_ id: CheckId, _ label: String, _ detail: String?, fix: String) -> Check {
        red(id, label, detail, fix: fix, hasStep: false)
    }

    package static func red(_ id: CheckId, _ label: String, _ detail: String?, fix: String, hasStep: Bool) -> Check {
        Check(id: id, state: .red(fix: fix), label: label, detail: detail, hasStep: hasStep)
    }

    package static func skipped(_ id: CheckId, _ label: String, _ detail: String) -> Check {
        skipped(id, label, detail, hasStep: false)
    }

    package static func skipped(_ id: CheckId, _ label: String, _ detail: String, hasStep: Bool) -> Check {
        Check(id: id, state: .skipped, label: label, detail: detail, hasStep: hasStep)
    }

    package var isRed: Bool {
        if case .red = state {
            return true
        }
        return false
    }

    /// Red, one of `ids`, and with a setup step that fixes it.
    package func needsStep(in ids: Set<CheckId>) -> Bool {
        isRed && hasStep && ids.contains(id)
    }

    package var isGreen: Bool {
        if case .green = state {
            return true
        }
        return false
    }
}

/// Who prints the checks: where no setup step fixes a red check, the setup's fix line names no rerun of the setup.
package enum ChecksPrinter {
    case doctor
    case setup
}

package extension [Check] {
    /// The checks a setup step can change that are not green: each gets its step.
    var needingStep: Set<CheckId> {
        Set(filter { $0.hasStep && !$0.isGreen }.map(\.id))
    }
}

/// `doctor` names each place devsite writes, written or not, so a user sees every place to look.
package func pathOrMissing(_ path: String, _ missing: String) -> String {
    exists(path) ? path : "\(path) (\(missing))"
}

package func pathOrNotWritten(_ path: String) -> String {
    pathOrMissing(path, "not written")
}

package extension Context {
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
