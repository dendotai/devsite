// The routes a load drops: a load replaces Caddy's live config with the config file as the write leaves it, so the plan names each live route that file does not hold.
import DevsiteMachine
import DevsiteSteps
import Foundation

extension Context {
    /// A load replaces the live config with the adapted Caddyfile, or with the JSON file, as the write leaves them, so it drops each route another tool added through the admin API at runtime.
    func droppedRoutes(_ plan: CaddyPlan) async -> [String] {
        guard let answer = await caddy("/config/apps/http/servers"), answer.succeeded,
              let live = Json.parse(answer.body) else { return [] }
        var adapted: [Json]
        if let caddyfile = plan.caddyfile {
            let staged = stageAfterWrite(caddyfile, plan.changes)
            defer { try? FileManager.default.removeItem(atPath: staged.dir) }
            let result = exec(
                "caddy",
                ["adapt", "--config", staged.file, "--adapter", "caddyfile"],
                seconds: TimeLimit.slow,
            )
            guard result.status == 0, let json = Json.parse(result.out) else {
                return [
                    """
                    cannot list the routes this load drops: `caddy adapt` fails on the Caddyfile \
                    as the write leaves it, and the load step shows Caddy's error
                    """,
                ]
            }
            adapted = allRoutes(json.value(at: ["apps", "http", "servers"]))
        } else {
            adapted = allRoutes(plan.nextJson?.value(at: ["apps", "http", "servers"]))
        }
        let kept = Set(adapted.flatMap(routeHosts))
        let keptHostless = adapted.filter { routeHosts($0).isEmpty }
        return allRoutes(live).compactMap { route in
            let hosts = routeHosts(route)
            let lost = hosts.isEmpty ? (keptHostless.contains(route) ? [] : ["every host"]) : hosts
                .filter { !kept.contains($0) }
            guard !lost.isEmpty else { return nil }
            let what = hosts.isEmpty
                ? "a route that matches every host" : "the route for \(lost.joined(separator: ", "))"
            let source = isSiteBlock(route)
                ? "from a Caddyfile site block that no file holds now (a file deleted since Caddy loaded it)"
                : "added at runtime by another tool"
            return "drops \(what), \(source)"
        }
    }

    /// The Caddyfile's directory as the write leaves it, in a temp directory: each changed file written, every other entry a link to the real one. `caddy adapt` resolves a relative import against the importing file's directory, so the staged Caddyfile imports the staged devsite.d; its imports that leave the directory (../shared) are made absolute, so they still reach the real files.
    private func stageAfterWrite(_ caddyfile: String, _ changes: [FileChange]) -> (file: String, dir: String) {
        let manager = FileManager.default
        let dir = (tempDir as NSString).appendingPathComponent("devsite-after-write-\(getpid())-\(UUID().uuidString)")
        try? manager.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func mirror(_ real: String, _ into: String) {
            let under = changes.filter { $0.abs.hasPrefix(real + "/") }
            var names = Set((try? manager.contentsOfDirectory(atPath: real)) ?? [])
            for change in under {
                names.insert(String(change.abs.dropFirst(real.count + 1).split(separator: "/")[0]))
            }
            for name in names {
                let from = "\(real)/\(name)", copy = "\(into)/\(name)"
                if let change = under.first(where: { $0.abs == from }) {
                    manager.createFile(atPath: copy, contents: Data(change.next.utf8))
                } else if under.contains(where: { $0.abs.hasPrefix(from + "/") }) {
                    try? manager.createDirectory(atPath: copy, withIntermediateDirectories: true)
                    mirror(from, copy)
                } else {
                    try? manager.createSymbolicLink(atPath: copy, withDestinationPath: from)
                }
            }
        }
        let real = (caddyfile as NSString).deletingLastPathComponent
        mirror(real, dir)
        let file = "\(dir)/\((caddyfile as NSString).lastPathComponent)"
        let next = changes.first { $0.abs == caddyfile }?.next ?? readText(caddyfile) ?? ""
        try? manager.removeItem(atPath: file)
        let absolute = next.replacing(/^([ \t]*import[ \t]+)(\.\.\/\S*)/.anchorsMatchLineEndings()) { match in
            "\(match.1)\(joinPath(real, String(match.2)))"
        }
        manager.createFile(atPath: file, contents: Data(absolute.utf8))
        return (file, dir)
    }
}

/// base joined with a relative path, each `..` taking off one directory, as Node's path.join does.
private func joinPath(_ base: String, _ relative: String) -> String {
    var parts = base.split(separator: "/").map(String.init)
    for part in relative.split(separator: "/").map(String.init) {
        if part == ".." {
            _ = parts.popLast()
        } else if part != "." {
            parts.append(part)
        }
    }
    return "/" + parts.joined(separator: "/")
}

/// Empty for a route that matches every host: one with no match set, or with a match set that has no host matcher.
private func routeHosts(_ route: Json) -> [String] {
    let sets = route["match"]?.items ?? []
    guard !sets.isEmpty, sets.allSatisfy({ $0["host"] != nil }) else { return [] }
    return sets.flatMap { $0["host"]?.items ?? [] }.compactMap { $0.text?.lowercased() }
}

private func allRoutes(_ servers: Json?) -> [Json] {
    (servers?.fields ?? []).flatMap { $0.value["routes"]?.items ?? [] }
}

/// Caddy keeps no source file per route. `caddy adapt` makes each Caddyfile site block one terminal route with a single subroute handler, so a live route of that shape that no config file holds came from a file deleted since Caddy loaded it.
private func isSiteBlock(_ route: Json) -> Bool {
    guard case .bool(true) = route["terminal"], let handle = route["handle"]?.items,
          handle.count == 1 else { return false }
    return handle[0]["handler"]?.text == "subroute"
}
