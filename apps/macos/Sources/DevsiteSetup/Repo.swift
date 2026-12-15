// The devSite names a repo declares, which `doctor` checks, by the rule of packages/devsite/src/names.mjs, the Vite plugin's one place that reads a name.
import DevsiteMachine
import Foundation

struct RepoProject {
    let name: String
    let project: String
}

/// A name the Vite plugin refuses: with a suffix devsite adds itself, or not one DNS label, because Caddy's `*.internal` and `*.localhost` route matches one label.
private func devSiteName(_ package: [String: Any], at path: String) throws(StopError) -> String? {
    guard let declared = (package["devSite"] as? [String: Any])?["name"] else { return nil }
    let shown = jsonText(declared)
    if let name = declared as? String, let suffix = name.firstMatch(of: /(?i)\.(internal|localhost)$/) {
        let bare = jsonText(String(name[..<suffix.range.lowerBound]))
        throw StopError("devSite.name \(shown) in \(path) carries a suffix devsite adds itself: write \(bare)")
    }
    guard let name = declared as? String, name.wholeMatch(of: /(?i)[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/) != nil else {
        throw StopError(
            """
            devSite.name \(shown) in \(path) is not one DNS label: \
            use letters, digits, and inner hyphens, with no dots
            """,
        )
    }
    return name
}

/// The repo's package.json and each one in apps/ and packages/.
func discoverProjects(_ repoRoot: String) throws(StopError) -> [RepoProject] {
    var candidates = ["\(repoRoot)/package.json"]
    for dir in ["apps", "packages"] {
        let base = "\(repoRoot)/\(dir)"
        let children = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
        candidates += children.sorted().map { "\(base)/\($0)/package.json" }
    }
    var found: [RepoProject] = []
    // Keyed lowercase: DNS is case-insensitive, so two names that differ in case are one name.
    var claimed: [String: String] = [:]
    for path in candidates {
        guard let data = FileManager.default.contents(atPath: path) else { continue }
        let package = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let declared = try devSiteName(package, at: path), !declared.isEmpty else { continue }
        let name = declared.lowercased()
        let project = package["name"] as? String ?? String(path.dropFirst(repoRoot.count + 1))
        if let owner = claimed[name] {
            throw StopError(
                """
                devSite.name \(jsonText(name)) is declared by both \(owner) and \(project) \
                — every project needs its own name
                """,
            )
        }
        claimed[name] = project
        found.append(RepoProject(name: name, project: project))
    }
    return found.sorted { $0.name < $1.name }
}
