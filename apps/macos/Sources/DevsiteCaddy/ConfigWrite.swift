// The one write of Caddy's config files, for the setup and for `uninstall`: each file whole, after one backup of the user's own. Under a root Caddy the files are root-owned, so each one is staged in the temp directory and copied into place in the one sudo call (ADR 0002).
import DevsiteMachine
import DevsiteSteps
import Foundation

func backups(_ userFile: String) -> (first: String, last: String) {
    ("\(userFile).pre-devsite", "\(userFile).bak")
}

/// userFile: the config file of the user's among the changes, which gets the backup; every other file is devsite's own. keepsOriginal: the first write, the setup's, backs the user's file up as .pre-devsite, which no later write replaces; any other write backs it up as .bak.
struct ConfigWrite {
    let changes: [FileChange]
    let userFile: String?
    let keepsOriginal: Bool

    /// None for an empty file, which the diff shows as new. A file that already holds devsite's lines is past its first write, even when an empty first one left no .pre-devsite.
    private var backup: (from: String, to: String)? {
        guard let userFile, changes.contains(where: { $0.abs == userFile }) else { return nil }
        let text = readText(userFile) ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let (first, last) = backups(userFile)
        let touched = exists(first) || hasImportLine(text) || text.contains("\"@id\": \"devsite.")
        return (userFile, keepsOriginal && !touched ? first : last)
    }

    private var dirsToMake: [String] {
        Set(changes.filter { $0.abs != userFile }.map { ($0.abs as NSString).deletingLastPathComponent }).sorted()
    }

    fileprivate func apply() throws(StepFailure) {
        func attempt(_ path: String, _ body: () throws -> Void) throws(StepFailure) {
            do {
                try body()
            } catch {
                throw StepFailure("could not write \(path): \(error.localizedDescription)")
            }
        }
        if let backup {
            try attempt(backup.to) {
                try Data(contentsOf: URL(fileURLWithPath: backup.from)).write(to: URL(fileURLWithPath: backup.to))
            }
        }
        for dir in dirsToMake {
            try attempt(dir) {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
        }
        for change in changes {
            try attempt(change.abs) { try Data(change.next.utf8).write(to: URL(fileURLWithPath: change.abs)) }
        }
    }

    fileprivate func rootCommands(_ temps: TempFiles) -> [RootCommand] {
        var commands: [[String]] = []
        if let backup {
            commands.append(["cp", backup.from, backup.to])
        }
        commands += dirsToMake.map { ["mkdir", "-p", $0] }
        commands += changes.map { ["cp", temps.write($0.next), $0.abs] }
        return commands.map { RootCommand($0) }
    }
}

func writeConfig(_ write: ConfigWrite, _ install: KnownInstall, _ temps: TempFiles) -> StepAction {
    install.user == .root ? .root(write.rootCommands(temps)) : .run { try write.apply() }
}
