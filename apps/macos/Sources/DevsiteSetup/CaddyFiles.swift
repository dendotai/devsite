// devsite's Caddy files: devsite owns the `devsite.d/` directory next to the Caddyfile, with the route for every devsite name (`node.caddy`) and the guard snippet a site of the user's own can import (`guard.caddy`). The user's Caddyfile gets one `import devsite.d/*.caddy # devsite` line, once. devsite keeps the storage Caddy already uses: with no `storage` line it pins that storage in the Caddyfile's global options block, beside the `on_demand_tls` ask that lets Caddy sign a certificate only for a name the node knows. A block the user has touched is never rewritten; a block that is purely devsite's own rendering is rendered again.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps
import Foundation

/// Shorter than the 7-day intermediate, as Caddy's docs require (168h made each leaf end at the same second as its intermediate); 120h still outlasts a weekend with the machine asleep.
private let leafLifetime = "120h"

/// The one line devsite puts in the user's Caddyfile. The comment tags the line for humans; the presence check accepts it moved or without the comment.
let importLine = "import devsite.d/*.caddy # devsite"

func hasImportLine(_ text: String) -> Bool {
    text.contains(/^import devsite\.d\/\*\.caddy(?:[ \t]+#.*)?$/.anchorsMatchLineEndings())
}

/// Caddy reads it on every machine: to-main on the pass through the Caddy's own route, passed on the request the main machine gets, which is never passed again.
private let passHeader = "Devsite-Pass"

let guardFile = "guard.caddy"
let nodeRouteFile = "node.caddy"

/// The LAN guard every devsite route starts with (ADR 0002): devsite's route to the node, and each site block of the user's own that imports devsite-guard.
let allowedSources = ["127.0.0.1", "::1", "100.64.0.0/10"]

private func guardLines(matcher: String) -> [String] {
    ["\t@\(matcher) not remote_ip \(allowedSources.joined(separator: " "))", "\tabort @\(matcher)"]
}

/// Caddy signs a certificate for a devsite name at its first TLS handshake (`on_demand` in the route); it asks the node first, so a LAN host cannot make it sign one per name it sends.
func askLines() -> [String] {
    [
        "\t# devsite: Caddy asks the devsite node before it signs a certificate for a name.",
        "\ton_demand_tls {",
        "\t\task http://127.0.0.1:\(nodePort)/tls-allowed",
        "\t}",
    ]
}

private func hasAsk(_ inner: String) -> Bool {
    inner.contains(/^[ \t]*on_demand_tls \{[\s\S]*?^[ \t]*\}/.anchorsMatchLineEndings())
}

func storagePinLines(_ root: String) -> [String] {
    [
        "\t# Pin PKI storage so Caddy's local CA is the SAME no matter how Caddy runs",
        "\t# it (the always-on service vs a foreground process). Every device trusts",
        "\t# this one CA root: \(rootCrt(in: root))",
        "\tstorage file_system {",
        "\t\troot \"\(root)\"",
        "\t}",
    ]
}

/// The snippet a site block of the user's own imports to take devsite's LAN guard in place of a default_bind. Its matcher name is devsite's, so it cannot clash with one in the user's block.
func renderGuardFile() -> String {
    (["# devsite: `import devsite-guard` in a site block keeps the LAN out of it", "(devsite-guard) {"]
        + guardLines(matcher: "devsite_outside") + ["}", ""]).joined(separator: "\n")
}

/// The "node not running" page, from the npm package's assets.
let nodeDownPage = String(bytes: PackageResources.node_down_html, encoding: .utf8) ?? ""

private let heredocEnd = "HTML"

/// The page goes into a Caddyfile heredoc that Caddy fills with placeholders, so a `{` followed by a name (`{env.X}` prints an env var) or a line equal to the heredoc's end must never reach it.
private func heredocLines(_ page: String, indent: String) throws(StopError) -> [String] {
    for (index, line) in page.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        if let brace = line.firstMatch(of: /\{\S/) {
            throw StopError(
                "assets/node-down.html line \(index + 1) holds `\(brace.0)`, which Caddy reads as a placeholder",
            )
        }
        if line.trimmingCharacters(in: .whitespaces) == heredocEnd {
            throw StopError("assets/node-down.html line \(index + 1) is `\(heredocEnd)`, which ends the page early")
        }
    }
    // The page's comments are notes for its editor, not for a visitor.
    var text = page.replacing(/<!--[\s\S]*?-->\n?/, with: "")
    if text.hasSuffix("\n") {
        text.removeLast()
    }
    return text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "\(indent)\($0)" }
}

/// Caddy's one route for every devsite name: the LAN guard, then the node; when the node does not answer, Caddy passes the request to the main machine or answers the "node not running" page itself. page nil answers one line of text, for the JSON printed to a Caddy with no Caddyfile. The page closes the connection: a browser keeps an open one whatever the DNS now says, so a phone would stay on this machine after another one took over (#110). Caddy closes HTTP/1.1 and HTTP/2 on that header but not HTTP/3, so Alt-Svc tells browsers not to use HTTP/3 for these names.
/// A phone keeps the old DNS answer for up to about 20 s, so a machine whose node refused the connection passes the request to the machine Tailscale's DNS names. The pass goes through this Caddy's own route (Devsite-Pass: to-main), because an error inside handle_errors shows no page. A request that may have run is not passed: Caddy itself sends only a safe one (a GET) to the node again, and passes it when that try is refused. A passed answer other than a 502 keeps the connection open, because Chrome loses modules of a page when each answer closes it.
func renderNodeRoute(page: String?) throws(StopError) -> String {
    let head = [
        "# devsite: the route for every devsite name, to the devsite node. init writes this file whole.",
        "*.internal, *.localhost {",
        "\ttls {",
        "\t\tissuer internal {",
        "\t\t\tlifetime \(leafLifetime)",
        "\t\t}",
        "\t\ton_demand",
        "\t}",
    ]
    let lines = try head + guardLines(matcher: "outside") + toMainLines() + relayedEncodeLines() + toNodeLines()
        + errorLines(down: downLines(page: page)) + ["}", ""]
    return lines.joined(separator: "\n")
}

/// The answer when no node takes the request: the page, or one line of text.
private func downLines(page: String?) throws(StopError) -> [String] {
    guard let page else {
        return [
            "\t\theader {",
            "\t\t\tAlt-Svc clear",
            "\t\t\tConnection close",
            "\t\t}",
            "\t\trespond \"devsite: the devsite node does not answer — run bunx devsite doctor\" 502",
        ]
    }
    return try [
        "\t\theader {",
        "\t\t\tContent-Type \"text/html; charset=utf-8\"",
        "\t\t\tCache-Control no-store",
        "\t\t\tAlt-Svc clear",
        "\t\t\tConnection close",
        "\t\t}",
        "\t\trespond <<\(heredocEnd)",
    ] + heredocLines(page, indent: "\t\t\t") + ["\t\t\t\(heredocEnd) 502"]
}

/// A request another machine passed here goes to the machine Tailscale's DNS names now.
private func toMainLines() -> [String] {
    [
        "\t@to-main header \(passHeader) to-main",
        "\treverse_proxy @to-main {",
        "\t\tdynamic a {",
        // The dot at the end: with no search domains, a DNS server that never replies costs 10 s for each nameserver in /etc/resolv.conf (20 s with Tailscale's two), not a minute.
        "\t\t\tname {host}.",
        "\t\t\tport 443",
        "\t\t\tresolvers 100.100.100.100",
        "\t\t\trefresh 1s",
        "\t\t\tversions ipv4",
        "\t\t}",
        "\t\theader_up Host {host}",
        "\t\theader_up \(passHeader) passed",
        "\t\ttransport http {",
        "\t\t\ttls_server_name {host}",
        "\t\t\tdial_timeout 1500ms",
        "\t\t\ttls_timeout 1500ms",
        "\t\t}",
        "\t}",
    ]
}

/// An answer this Caddy sends to another machine's relay crosses the tailnet, where a page's JavaScript compressed is about 4 times smaller; one a browser on this machine asks for stays as it is, as compressing it costs CPU and saves no time (#271).
private func relayedEncodeLines() -> [String] {
    [
        "\t@relayed header \(relayedHeader) *",
        "\tencode @relayed zstd gzip",
    ]
}

/// Inside reverse_proxy, because Caddy runs a bare header line before the guard. A 101 goes past it, so a WebSocket still opens. The cap keeps Caddy's connections under the node's listen queue (128 on macOS), so a page's module burst gets no reset (#233).
private func toNodeLines() -> [String] {
    [
        "\treverse_proxy 127.0.0.1:\(nodePort) {",
        "\t\ttransport http {",
        "\t\t\tmax_conns_per_host 100",
        "\t\t}",
        "\t\t@answer status 2xx 3xx 4xx 5xx",
        "\t\thandle_response @answer {",
        "\t\t\theader >Alt-Svc clear",
        "\t\t\tcopy_response",
        "\t\t}",
        "\t}",
    ]
}

/// A refused connection to the node passes the request to the main machine through this Caddy's own route; any other error answers `down`.
private func errorLines(down: [String]) -> [String] {
    [
        "\thandle_errors 502 503 504 {",
        "\t\t@pass {",
        "\t\t\thost *.internal",
        "\t\t\tnot header \(passHeader) *",
        "\t\t\tnot header \(relayedHeader) *",
        "\t\t\texpression `{http.error.message}.startsWith(\"dial tcp 127.0.0.1:\(nodePort)\")`",
        "\t\t}",
        "\t\thandle @pass {",
        "\t\t\treverse_proxy 127.0.0.1:443 {",
        "\t\t\t\theader_up Host {host}",
        "\t\t\t\theader_up \(passHeader) to-main",
        "\t\t\t\ttransport http {",
        "\t\t\t\t\ttls_server_name {host}",
        "\t\t\t\t\ttls_insecure_skip_verify",
        "\t\t\t\t}",
        "\t\t\t\t@down status 502",
        "\t\t\t\thandle_response @down {",
        "\t\t\t\t\theader {",
        "\t\t\t\t\t\t>Alt-Svc clear",
        "\t\t\t\t\t\t>Connection close",
        "\t\t\t\t\t}",
        "\t\t\t\t\tcopy_response",
        "\t\t\t\t}",
        "\t\t\t\t@answer status 2xx 3xx 4xx 5xx",
        "\t\t\t\thandle_response @answer {",
        "\t\t\t\t\theader >Alt-Svc clear",
        "\t\t\t\t\tcopy_response",
        "\t\t\t\t}",
        "\t\t\t}",
        "\t\t}",
        "\t\thandle {",
    ] + down.map { $0.isEmpty ? $0 : "\t\($0)" } + [
        "\t\t}",
        "\t}",
    ]
}

// MARK: - The Caddyfile edit

/// A global options block is a bare `{` at column 0 (Caddy allows at most one, and it must precede every site block). Nested braces are indented in any conventionally formatted file, so the first column-0 `}` closes it.
struct GlobalBlock {
    let range: Range<String.Index>
    let full: String
    let inner: String
}

func findGlobalBlock(_ text: String) -> GlobalBlock? {
    guard let match = text.firstMatch(of: /^\{[ \t]*\n([\s\S]*?)^\}[ \t]*(?:\n|$)/.anchorsMatchLineEndings())
    else { return nil }
    return GlobalBlock(range: match.range, full: String(match.0), inner: String(match.1))
}

/// What is left of a global options block once devsite's own directives and comments are dropped: empty means the block was devsite's own rendering.
private func foreignGlobalDirectives(_ inner: String) -> [String] {
    let withoutOwn = inner
        .replacing(
            /^[ \t]*storage file_system \{[\s\S]*?^[ \t]*\}\n?/.anchorsMatchLineEndings(),
            with: "",
            maxReplacements: 1,
        )
        .replacing(
            /^[ \t]*on_demand_tls \{[\s\S]*?^[ \t]*\}\n?/.anchorsMatchLineEndings(),
            with: "",
            maxReplacements: 1,
        )
    return withoutOwn.split(separator: "\n", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && !$0.hasPrefix("#") }
}

private func isBind(_ line: Substring) -> Bool {
    line.contains(/^\s*default_bind\b/)
}

func defaultBinds(_ text: String) -> [String] {
    (findGlobalBlock(text)?.full.split(separator: "\n", omittingEmptySubsequences: false) ?? [])
        .filter(isBind).map { $0.trimmingCharacters(in: .whitespaces) }
}

private func trimBlankLines(_ text: String) -> String {
    text.replacing(/^(?:[ \t]*\n)+/, with: "").replacing(/(?:\n[ \t]*)+$/, with: "")
}

/// The Caddyfile with devsite's lines. pinRoot: the storage to pin, nil when the config names its own. dropBinds: the one exception to never rewriting the user's global block, because Caddy as the user cannot start with a default_bind (ADR 0002) and the guard does its job.
func planCaddyfile(_ existing: String, pinRoot: String?, dropBinds: Bool) -> (next: String, removedBinds: [String]) {
    var text = existing
    let removedBinds = dropBinds ? defaultBinds(text) : []
    if let block = findGlobalBlock(text), !removedBinds.isEmpty {
        let lines = block.full.split(separator: "\n", omittingEmptySubsequences: false).filter { !isBind($0) }
        text.replaceSubrange(block.range, with: lines.joined(separator: "\n"))
    }

    // The global options block lives in the Caddyfile, first. Purely devsite's own rendering is rendered again, keeping the pinned storage; one the user touched keeps every byte, and devsite adds each of its lines the block lacks, once; with none, devsite makes one for its lines.
    let pin = pinRoot.map(storagePinLines) ?? []
    var newBlock: [String]? = pin + askLines()
    if let block = findGlobalBlock(text) {
        if foreignGlobalDirectives(block.inner).isEmpty {
            let kept = block.inner.firstMatch(of: /^\s*root\s+"?([^"\n]+?)"?\s*$/.anchorsMatchLineEndings())
                .map { String($0.1) }
            newBlock = (kept.map(storagePinLines) ?? pin) + askLines()
            text.removeSubrange(block.range)
        } else {
            let add = (block.inner.contains("storage file_system") ? [] : pin) + (hasAsk(block.inner) ? [] : askLines())
            if !add.isEmpty, let closing = block.full.lastIndex(of: "}") {
                let augmented = "\(block.full[..<closing])\(add.joined(separator: "\n"))\n\(block.full[closing...])"
                text.replaceSubrange(block.range, with: augmented)
            }
            newBlock = nil
        }
    }
    if let newBlock {
        text = "\((["{"] + newBlock + ["}"]).joined(separator: "\n"))\n\n\(text.replacing(/^(?:[ \t]*\n)+/, with: ""))"
    }

    if !hasImportLine(text) {
        if let after = findGlobalBlock(text) {
            // Right after the global block, which must stay first.
            text.insert(contentsOf: "\n\(importLine)\n", at: after.range.upperBound)
        } else {
            text = "\(importLine)\n\n\(text)"
        }
    }
    return ("\(trimBlankLines(text))\n", removedBinds)
}

/// `devsite caddy-files <dir> [--page <file>]`: writes guard.caddy and node.caddy into dir as the setup writes them, with the page of the file given, for the npm package's tests that run a real Caddy on devsite's route; 1 on a page the route refuses.
package func caddyFilesCommand(args: [String]) -> Int32 {
    var rest = args[...]
    guard let dir = rest.popFirst() else {
        FileHandle.standardError.write(Data("usage: devsite caddy-files <dir> [--page <file>]\n".utf8))
        return 1
    }
    var page = nodeDownPage
    if rest.popFirst() == "--page", let file = rest.popFirst() {
        page = readText(file) ?? ""
    }
    do {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try renderGuardFile().write(toFile: "\(dir)/\(guardFile)", atomically: true, encoding: .utf8)
        try renderNodeRoute(page: page).write(toFile: "\(dir)/\(nodeRouteFile)", atomically: true, encoding: .utf8)
    } catch {
        FileHandle.standardError.write(Data("\((error as? StopError)?.message ?? error.localizedDescription)\n".utf8))
        return 1
    }
    return 0
}
