// The setup's edit of the user's Caddyfile: one `import devsite.d/*.caddy # devsite` line, once, which brings in devsite's own files (NodeRoute.swift, LanGuard.swift). devsite keeps the storage Caddy already uses: with no `storage` line it pins that storage in the global options block, beside the `on_demand_tls` ask that lets Caddy sign a certificate only for a name the node knows. A block the user has touched is never rewritten; a block that is purely devsite's own rendering is rendered again.
import DevsiteNodeApi
import Foundation

/// The one line devsite puts in the user's Caddyfile. The comment tags the line for humans; the presence check accepts it moved or without the comment.
let importLine = "import devsite.d/*.caddy # devsite"

func hasImportLine(_ text: String) -> Bool {
    text.contains(/^import devsite\.d\/\*\.caddy(?:[ \t]+#.*)?$/.anchorsMatchLineEndings())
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
