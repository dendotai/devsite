// The diff the setup and `uninstall` show before they write a file, and the temp files they make it from.
import DevsiteMachine
import Foundation

/// One planned file write. rel: the diff's label, the path relative to the Caddyfile's directory. generated: what a file devsite writes whole is; the plan names such a file in one line, and --dry-run prints its diff.
package struct FileChange {
    package let rel: String
    package let abs: String
    package let next: String
    package let generated: String?

    package init(rel: String, abs: String, next: String, generated: String?) {
        self.rel = rel
        self.abs = abs
        self.next = next
        self.generated = generated
    }
}

/// The files the setup writes to show a diff or to copy into place under sudo, as `devsite.next.<pid>.<n>` in the temp directory, so a later run deletes them when this one no longer runs.
package final class TempFiles {
    private let dir: String
    private var paths: [String] = []

    package init(dir: String) {
        self.dir = dir
    }

    /// One count for every instance in the process, so two sets of temp files never take one name.
    private nonisolated(unsafe) static var written = 0
    private static let lock = NSLock()

    package func write(_ text: String) -> String {
        let number = Self.lock.withLock {
            defer { Self.written += 1 }
            return Self.written
        }
        let path = (dir as NSString).appendingPathComponent("devsite.next.\(getpid()).\(number)")
        paths.append(path)
        FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
        return path
    }

    package func removeAll() {
        for path in paths {
            try? FileManager.default.removeItem(atPath: path)
        }
        paths = []
    }
}

package extension Context {
    var tempDir: String {
        // TMPDIR, as `init`'s Node read it for the directory it wrote its temp files to.
        env["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? NSTemporaryDirectory()
    }

    /// Earlier runs of `init` left their temp files behind, and a crash still can. A running pid is another run, which deletes its own.
    func removeDeadRunsTempFiles() {
        let dir = tempDir
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        for name in names {
            guard let match = name.wholeMatch(of: /devsite\.next\.(\d+)\.\d+/), let pid = Int32(match.1) else {
                continue
            }
            // Signal 0 tests a pid without signalling it: ESRCH means no process holds it; EPERM means one does, as another user.
            if kill(pid, 0) != 0, errno == ESRCH {
                try? FileManager.default.removeItem(atPath: (dir as NSString).appendingPathComponent(name))
            }
        }
    }

    /// diff's contract: exit 0 identical, exit 1 different; any other exit must never read as a change and lead to a write over a diff nobody saw. By its full path, as tests put only stand-ins on PATH.
    private func unifiedDiff(_ change: FileChange, _ temps: TempFiles) throws -> String {
        let current = exists(change.abs) ? change.abs : "/dev/null"
        let label = current == "/dev/null" ? "/dev/null" : change.rel
        let diff = exec(
            "/usr/bin/diff",
            ["-u", "-L", label, "-L", change.rel, current, temps.write(change.next)],
            seconds: TimeLimit.read,
        )
        guard !diff.missing,
              diff.status <= 1 else { throw StopError("could not diff \(change.rel): diff exited \(diff.status)") }
        return diff.raw
    }

    private func paintDiff(_ diff: String) -> String {
        diff.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            if line.hasPrefix("+++ ") || line.hasPrefix("--- ") {
                return paint(.bold, String(line))
            }
            if line.hasPrefix("@@") {
                return paint(.cyan, String(line))
            }
            if line.hasPrefix("+") {
                return paint(.green, String(line))
            }
            return line.hasPrefix("-") ? paint(.red, String(line)) : String(line)
        }.joined(separator: "\n")
    }

    /// The diff names a file by its path under the Caddyfile's directory, so its heading says which directory that is.
    private func relativeNote(_ changes: [FileChange]) -> String {
        guard let change = changes.first(where: { $0.rel != $0.abs }),
              change.abs.hasSuffix("/\(change.rel)") else { return "" }
        return " (relative paths are in \(change.abs.dropLast(change.rel.count + 1)))"
    }

    /// Each piece ends with its own newline, so the pieces make one multi-file unified diff, whose relative labels patch(1) applies with -p0 from the Caddyfile's directory.
    func printDiff(_ changes: [FileChange], _ temps: TempFiles) throws {
        let diff = try changes.map { try unifiedDiff($0, temps) }.joined()
        write("\n\(paint(.bold, "The diff\(relativeNote(changes))"))\n\n\(paintDiff(diff))\n")
    }
}
