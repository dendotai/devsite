// The page for a project whose dev server does not answer, and for a name no project has used on this machine: assets/offline.html in the npm package, with its tokens filled.

/// A project's name from a Host header the route sends: `<name>.internal` or `<name>.localhost`, any port.
func projectName(ofHost host: String?) -> String? {
    guard let host,
          let match = host.lowercased().wholeMatch(of: /([^.:]+)\.(?:internal|localhost)(?::\d+)?/)
    else { return nil }
    let name = String(match.1)
    return isName(name) ? name : nil
}

/// One DNS label, as names.mjs checks a devSite.name.
func isName(_ name: String) -> Bool {
    name.wholeMatch(of: /(?i)[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/) != nil
}

/// What the offline page shows of a project.
struct LastRun {
    let project: String
    let folder: String
    let machine: String
    let live: Bool
    let lastUsed: String
    let startLine: String?
}

/// 404: no project of that name has run on this machine; 503: one has, and its dev server does not answer, or the node cannot ask the other machines yet.
func offlineStatus(_ run: LastRun?, noList: Bool) -> Int {
    run == nil && !noList ? 404 : 503
}

private func html(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
        if "&<>\"'".unicodeScalars.contains(scalar) {
            out += "&#\(scalar.value);"
        } else {
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}

private let template: String = {
    // The file is UTF-8 HTML, so the decode never fails.
    let page = String(bytes: PackageResources.offline_html, encoding: .utf8) ?? ""
    // The design-source comment at the top of the file, and the line break after it.
    guard let comment = page.firstRange(of: /<!--[\s\S]*?-->\n?/) else { return page }
    return page.replacingCharacters(in: comment, with: "")
}()

/// noList: the node has no list of the other machines yet, so a name live on one of them cannot be found.
func renderOfflinePage(host: String, run: LastRun?, noList: Bool) -> String {
    let hostTag = "<em class=\"host\">\(html(host))</em>"
    let heading = noList
        ? "devsite cannot look for \(hostTag) on your other machines yet"
        : "dev server for \(hostTag) is not running"
    let lastRanFacts: String = if let run {
        ([
            "<dl>",
            "<dt>last ran in</dt><dd>\(html(run.folder))</dd>",
        ] + (run.startLine.map { ["<dt>started with</dt><dd>\(html($0))</dd>"] } ?? []) + [
            "<dt>on</dt><dd>\(html(run.machine))</dd>",
            "<dt>last used</dt><dd>\(html(run.lastUsed))</dd>",
            "<dt>live</dt><dd>\(run.live ? "yes" : "no")</dd>",
            "</dl>",
        ]).joined(separator: "\n    ")
    } else {
        "<p>No project named <em class=\"host\">\(html(projectName(ofHost: host) ?? host))</em>"
            + " has run on this machine.</p>"
    }
    let facts = noList
        ? (["<p>Tailscale is not connected.</p>"] + (run == nil ? [] : [lastRanFacts])).joined(separator: "\n    ")
        : lastRanFacts
    var page = template
        .replacingOccurrences(of: "__HOST__", with: html(host))
        .replacingOccurrences(of: "__PROJECT__", with: html(run?.project ?? ""))
        .replacingOccurrences(of: "__STATUS_CODE__", with: String(offlineStatus(run, noList: noList)))
    // One replacement each, after the tokens above, so a host or a folder that holds a token's text is not filled again.
    if let range = page.range(of: "__HEADING__") {
        page.replaceSubrange(range, with: heading)
    }
    if let range = page.range(of: "__FACTS__") {
        page.replaceSubrange(range, with: facts)
    }
    return page
}
