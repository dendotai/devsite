// devsite's part of the user's Caddy config, as `uninstall` removes it: the objects the setup tags `devsite.*` in a JSON config or a live one (CaddyJson.swift), and the lines the setup writes in a Caddyfile (Caddyfile.swift), each matched as the setup writes it, so an object or a line of the user's own stays.

/// The user's config file as it is and without devsite's part. details: the objects a JSON file loses, for the plan. firstBackup: Caddyfile.pre-devsite, when the setup saved one.
struct ConfigWithoutDevsite {
    let text: String
    let next: String
    let details: [String]
    let firstBackup: String?
}

private func isDevsiteTag(_ tag: String) -> Bool {
    tag.hasPrefix("devsite.")
}

/// The tag of the outermost object tagged devsite.*, searched in document order.
private func firstDevsiteTag(_ node: Json) -> String? {
    switch node {
    case let .array(items):
        return items.lazy.compactMap(firstDevsiteTag).first
    case let .object(fields):
        if let tag = node["@id"]?.text, isDevsiteTag(tag) {
            return tag
        }
        return fields.lazy.compactMap { firstDevsiteTag($0.value) }.first
    default:
        return nil
    }
}

private func describeTag(_ tag: String) -> String {
    if let inServer = tag.wholeMatch(of: /devsite\.(node|errors)\.(.+)/) {
        return inServer.1 == "node"
            ? "devsite's route in server \(inServer.2)"
            : "the \"devsite node not running\" page in server \(inServer.2)"
    }
    return switch tag {
    case "devsite.tls": "devsite's TLS policy"
    case "devsite.ask": "devsite's on-demand ask"
    default: "devsite's object"
    }
}

/// The server the setup added holds nothing of the user's once devsite's routes are gone: no route, no error route, and no field the setup did not write.
private func holdsOnlyDevsite(_ server: Json) -> Bool {
    guard let fields = server.fields else { return false }
    func untagged(_ list: Json?) -> Bool {
        list?.items?.contains { !($0["@id"]?.text.map(isDevsiteTag) ?? false) } ?? false
    }
    let errors = server["errors"]
    return fields.allSatisfy { ["listen", "routes", "errors"].contains($0.key) }
        && (errors.map { $0.fields?.allSatisfy { $0.key == "routes" } ?? false } ?? true)
        && !untagged(server["routes"]) && !untagged(errors?["routes"])
}

/// The ops that delete devsite's part of config, in the order they run: the server the setup added, when nothing of the user's is in it, then each object tagged devsite.* that is left.
func removalOps(_ config: Json?) -> [AdminOp] {
    var current = config.flatMap { $0 == .null ? nil : $0 } ?? .object([])
    var ops: [AdminOp] = []
    let server = ["apps", "http", "servers", devsiteServer]
    if let found = current.value(at: server), holdsOnlyDevsite(found) {
        ops.append(AdminOp(
            method: "DELETE", path: adminConfigPath(server), body: .null,
            planLine: "deletes the server \(devsiteServer), which init added",
        ))
        current = applyOp(current, ops[ops.count - 1])
    }
    while let tag = firstDevsiteTag(current) {
        ops.append(AdminOp(
            method: "DELETE", path: "/id/\(tag)", body: .null, planLine: "deletes \(describeTag(tag)) (\(tag))",
        ))
        current = applyOp(current, ops[ops.count - 1])
    }
    return ops
}

/// The Caddyfile with devsite's own lines deleted: the import line, each `import devsite-guard`, the ask, and the storage pin, each matched as the setup writes it, so a storage line or an ask of the user's own stays. A global options block left with nothing in it goes too.
/// before: Caddyfile.pre-devsite. The setup renders a global block that holds only a storage line again as its own pin, so a storage line there is the user's, and only devsite's comment above it goes.
func caddyfileWithoutDevsite(_ text: String, before: String?) -> String {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var drop = Set(lines.indices.filter {
        lines[$0].wholeMatch(of: /import devsite\.d\/\*\.caddy(?:[ \t]+#.*)?/) != nil
            || lines[$0].wholeMatch(of: /[ \t]*import[ \t]+devsite-guard(?:[ \t]+#.*)?[ \t]*/) != nil
    })
    if let block = findGlobalBlock(text) {
        let userStorage = before?.contains(/^[ \t]*storage\b/.anchorsMatchLineEndings()) ?? false
        drop.formUnion(globalBlockDrops(block, text, lines, drop, userStorage: userStorage))
    }
    return keptLines(lines, drop)
}

private func trimmedLine(_ lines: [String], _ index: Int) -> String? {
    lines.indices.contains(index) ? lines[index].trimmingCharacters(in: .whitespaces) : nil
}

/// The lines of devsite's ask and storage pin in the global options block, and the whole block when nothing else is left in it. dropped: the lines already deleted.
private func globalBlockDrops(
    _ block: GlobalBlock, _ text: String, _ lines: [String], _ dropped: Set<Int>, userStorage: Bool,
) -> Set<Int> {
    func trimmed(_ index: Int) -> String? {
        trimmedLine(lines, index)
    }
    var drop = dropped
    let open = text[..<block.range.lowerBound].count(where: { $0 == "\n" })
    let close = open + block.full.replacing(/\n$/, with: "").count(where: { $0 == "\n" })
    let ask = askLines().map { $0.trimmingCharacters(in: .whitespaces) }
    let pin = storagePinLines("").map { $0.trimmingCharacters(in: .whitespaces) }
    let inner = (open + 1) ..< max(open + 1, close)
    for index in inner {
        if trimmed(index) == ask[1], trimmed(index + 1) == ask[2], trimmed(index + 2) == ask[3] {
            drop.formUnion((trimmed(index - 1) == ask[0] ? index - 1 : index) ... index + 2)
        }
        if trimmed(index) == "storage file_system {",
           trimmed(index + 1)?.contains(/^root\s/) == true,
           trimmed(index + 2) == "}",
           trimmed(index - 3) == pin[0],
           trimmed(index - 2) == pin[1],
           trimmed(index - 1)?.hasPrefix("# this one CA root:") == true
        {
            drop.formUnion((index - 3) ... (userStorage ? index - 1 : index + 2))
        }
    }
    if inner.allSatisfy({ drop.contains($0) || trimmed($0) == "" }) {
        drop.formUnion(open ... close)
    }
    return drop
}

/// A deleted line between two blank lines leaves one blank line.
private func keptLines(_ lines: [String], _ drop: Set<Int>) -> String {
    var kept: [String] = []
    var index = 0
    while index < lines.count {
        if drop.contains(index) {
            while drop.contains(index + 1) {
                index += 1
            }
            if kept.last?.trimmingCharacters(in: .whitespaces) == "", trimmedLine(lines, index + 1) == "" {
                index += 1
            }
            index += 1
            continue
        }
        kept.append(lines[index])
        index += 1
    }
    let next = kept.joined(separator: "\n").replacing(/^(?:[ \t]*\n)+/, with: "")
    let end = next.lastIndex { !$0.isWhitespace }
    return end.map { "\(next[...$0])\n" } ?? ""
}
