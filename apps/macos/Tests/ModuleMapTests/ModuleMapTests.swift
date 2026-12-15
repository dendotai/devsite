// The module map of `## Code layout` in the repo's CLAUDE.md, against the targets in Package.swift and the `import` lines in Sources. SwiftPM's `--explicit-target-dependency-import-check` cannot do it: the default build system ignores the flag (swiftlang/swift-package-manager#9620), and the check never reads an import of another package, such as SwiftNIO.
import DevsiteMachine
import Foundation
import Testing

private let package = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path

/// The modules of macOS's SDK the app imports; any other import is a target or a package, which Package.swift lists.
private let systemModules: Set = [
    "AppKit", "CryptoKit", "Darwin", "Dispatch", "Foundation", "Network", "Security", "os",
]

private struct Target: Decodable {
    let name: String
    let type: String
    let dependencies: [[String: [Part?]]]

    /// A dependency is `{"byName": ["<target>", null]}` or `{"product": ["<product>", "<package>", …]}`; a condition in it is no text.
    struct Part: Decodable {
        let text: String?

        init(from decoder: Decoder) {
            text = try? decoder.singleValueContainer().decode(String.self)
        }
    }

    var imports: Set<String> {
        Set(dependencies.flatMap(\.values).compactMap { $0.first??.text })
    }
}

private struct Row {
    let module: String
    let planned: Bool
    let mayImport: Set<String>
}

/// The targets of Package.swift, tests left out, as SwiftPM reads them.
private func readTargets() throws -> [Target] {
    struct Package: Decodable {
        let targets: [Target]
    }
    // `swift test` holds the lock of the package's own .build directory, so this reads with another one.
    let scratch = NSTemporaryDirectory() + "module-map-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: scratch) }
    let dump = ProgramCall(
        "swift", ["package", "--package-path", package, "--scratch-path", scratch, "dump-package"],
        env: ProcessInfo.processInfo.environment, seconds: TimeLimit.slow,
    ).runNow()
    let json = try #require(dump.succeeded, "`swift package dump-package` gave no answer")
    return try JSONDecoder().decode(Package.self, from: Data(json.utf8)).targets.filter { $0.type != "test" }
}

private func readMap() throws -> [Row] {
    let text = try #require(readText("\(package)/../../CLAUDE.md"))
    let section = try #require(text.components(separatedBy: "\n## Code layout\n").dropFirst().first)
        .components(separatedBy: "\n## ")[0]
    return section.split(separator: "\n").filter { $0.hasPrefix("| `") }.map { line in
        let cells = line.split(separator: "|").map(String.init)
        func names(_ cell: String) -> [String] {
            cell.matches(of: /`([^`]+)`/).map { String($0.1) }
        }
        return Row(
            module: names(cells[0]).first ?? "", planned: cells[0].contains("(planned)"),
            mayImport: Set(names(cells.last ?? "")),
        )
    }
}

@Test func `each target is in the module map, and a planned module has no target yet`() throws {
    let map = try readMap()
    #expect(try Set(readTargets().map(\.name)) == Set(map.filter { !$0.planned }.map(\.module)))
}

@Test func `a target depends only on the modules the map lists for it`() throws {
    let targets = try readTargets()
    let modules = Set(targets.map(\.name))
    for row in try readMap() {
        guard let target = targets.first(where: { $0.name == row.module }) else { continue }
        // A module that may import nothing takes no package either, SwiftNIO included.
        let checked = row.mayImport.isEmpty ? target.imports : target.imports.intersection(modules)
        let unlisted = checked.subtracting(row.mayImport).sorted()
        #expect(unlisted.isEmpty, "CLAUDE.md does not let \(row.module) import \(unlisted.joined(separator: ", "))")
    }
}

@Test func `a file imports only what Package.swift lists for its target`() throws {
    for target in try readTargets() {
        let dir = "\(package)/Sources/\(target.name)"
        let files = (FileManager.default.enumerator(atPath: dir)?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix(".swift") }
        #expect(!files.isEmpty, "no Swift file in \(dir)")
        for file in files {
            let text = try #require(readText("\(dir)/\(file)"))
            let importLine = #/
            ^\s*(?:@\w+(?:\(\w+\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?
            import\s+(?:(?:class|enum|func|let|protocol|struct|typealias|var)\s+)?(\w+)
            /#
            for match in text.matches(of: importLine.anchorsMatchLineEndings()) {
                let module = String(match.1)
                #expect(
                    systemModules.contains(module) || target.imports.contains(module),
                    "\(target.name)/\(file) imports \(module), which Package.swift does not list for \(target.name)",
                )
            }
        }
    }
}
