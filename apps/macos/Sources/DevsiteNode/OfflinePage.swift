// The page for a project whose dev server does not answer, and for a name no project has used on this machine: assets/offline.html in the npm package, with its tokens filled.
import DevsiteNodeApi
import DevsitePeers

/// What the offline page shows of a project.
private struct LastRun {
    let project: String
    let folder: String
    let machine: String
    let live: Bool
    let lastUsed: String
    let startLine: String?
}

/// 404: no project of that name has run on this machine; 503: one has, and its dev server does not answer, or the node cannot ask the other machines yet.
private func offlineStatus(_ run: LastRun?, noList: Bool) -> Int {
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

/// The page's script writes a moment in the viewer's local time; a day, from an older devsite, stays as it is.
private func lastUsedHtml(_ lastUsed: String) -> String {
    lastUsed.contains("T") ? "<time datetime=\"\(html(lastUsed))\">\(html(lastUsed))</time>" : html(lastUsed)
}

private let template: String = {
    // The file is UTF-8 HTML, so the decode never fails.
    let page = String(bytes: PackageResources.offline_html, encoding: .utf8) ?? ""
    // The design-source comment at the top of the file, and the line break after it.
    guard let comment = page.firstRange(of: /<!--[\s\S]*?-->\n?/) else { return page }
    return page.replacingCharacters(in: comment, with: "")
}()

/// noList: the node has no list of the other machines yet, so a name live on one of them cannot be found.
private func renderOfflinePage(host: String, run: LastRun?, noList: Bool) -> String {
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
            "<dt>last used</dt><dd>\(lastUsedHtml(run.lastUsed))</dd>",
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

extension LiveNames {
    /// The newest run of a name, from this machine's state or another machine's node.
    private func lastRun(_ name: String, others: [PeerRecord]) -> LastRun? {
        var newest = projects[name].map { here in
            LastRun(
                project: here.project, folder: here.folder, machine: here.machine, live: here.live,
                lastUsed: here.lastUsed,
                startLine: projects.startLine(of: here),
            )
        }
        for record in others {
            let lastUsed = record.project.lastUsed ?? ""
            if let newest, newest.lastUsed >= lastUsed {
                continue
            }
            newest = LastRun(
                project: record.project.project ?? name, folder: record.project.folder, machine: record.peer.machine,
                live: record.project.live, lastUsed: lastUsed, startLine: record.project.startLine,
            )
        }
        return newest
    }

    /// The status and the page for a name that is live nowhere.
    func offlinePage(host: String, name: String, others: [PeerRecord]) -> (status: Int, page: String) {
        let run = lastRun(name, others: others)
        // The node has no list of the other machines while Tailscale is not running, and a .localhost name never goes to another machine.
        let noList = tailnet.last == nil && hostname(of: host.lowercased()).hasSuffix(tailnetSuffix)
        return (offlineStatus(run, noList: noList), renderOfflinePage(host: host, run: run, noList: noList))
    }
}
