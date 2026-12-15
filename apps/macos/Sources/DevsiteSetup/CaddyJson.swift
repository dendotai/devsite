// devsite's part of a Caddy JSON config, for a Caddy with no Caddyfile: the route to the node and its error route (the "node not running" page and the pass to the main machine) first in each server that listens on 443, the TLS policy, and the on-demand ask. Each carries an `@id` tag, so a rerun replaces devsite's own objects by tag and never touches an object of the user's (#86).
import DevsiteMachine
import DevsiteSteps
import Foundation

/// What `caddy adapt` makes of devsite's route and the ask, untagged.
struct DevsiteObjects {
    let route: Json
    let errors: Json
    let policy: Json
    let ask: Json
}

/// One admin API request. A PUT to a path whose last segment is an array index inserts there; any other PUT sets a key the config lacks. planLine: what the request does, as the plan prints it.
struct AdminOp {
    let method: String
    let path: String
    let body: Json
    let planLine: String
}

/// A config file of the user's as read: its text, for its indent, and its JSON.
struct JsonFile {
    let text: String
    let config: Json
}

/// A config file that parses as a JSON object; nil for one that does not (another adapter's format) or cannot be read.
func readJsonConfig(_ path: String) -> JsonFile? {
    guard let text = readText(path), let config = Json.parse(text), config.fields != nil else { return nil }
    return JsonFile(text: text, config: config)
}

/// The parts of an adapted config that make devsite's objects: the one server's first route and first error route, the first TLS policy, and the ask.
func devsiteObjects(_ adapted: Json) throws(StopError) -> DevsiteObjects {
    let server = adapted.value(at: ["apps", "http", "servers"])?.fields?.first?.value
    let automation = adapted.value(at: ["apps", "tls", "automation"])
    guard let route = server?.value(at: ["routes", "0"]),
          let errors = server?.value(at: ["errors", "routes", "0"]),
          let policy = automation?.value(at: ["policies", "0"]),
          let ask = automation?["on_demand"]
    else { throw StopError("`caddy adapt` made no route, error route, TLS policy, or ask for devsite") }
    return DevsiteObjects(route: route, errors: errors, policy: policy, ask: ask)
}

let devsiteServer = "devsite"
private let policyTag = "devsite.tls"
private let askTag = "devsite.ask"

private func routeTag(_ server: String) -> String {
    "devsite.node.\(server)"
}

private func errorsTag(_ server: String) -> String {
    "devsite.errors.\(server)"
}

private func tagged(_ tag: String, _ object: Json) -> Json {
    .object([("@id", .string(tag))] + (object.fields ?? []).filter { $0.key != "@id" })
}

/// Caddy's listen addresses: an optional network (`tcp/`), a host, and a port or a port range.
private func listensOn443(_ server: Json) -> Bool {
    guard let listen = server["listen"]?.items else { return false }
    return listen.contains { address in
        let text = address.text ?? ""
        let port = text.replacing(/^[a-z0-9]+\//, with: "").split(separator: ":", omittingEmptySubsequences: false)
            .last.map(String.init) ?? ""
        let bounds = port.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard let from = bounds.first ?? nil else { return false }
        let upper = bounds.count > 1 ? bounds[1] : from
        return upper.map { from <= 443 && $0 >= 443 } ?? false
    }
}

/// The outermost object whose tag is `tag`, searched in document order.
private func findTagged(_ node: Json, _ tag: String) -> Json? {
    switch node {
    case let .array(items):
        return items.lazy.compactMap { findTagged($0, tag) }.first
    case let .object(fields):
        if node["@id"]?.text == tag {
            return node
        }
        return fields.lazy.compactMap { findTagged($0.value, tag) }.first
    default:
        return nil
    }
}

/// encodeURIComponent's set: letters, digits, and -_.!~*'() stay.
func adminConfigPath(_ path: [String]) -> String {
    var allowed = CharacterSet.alphanumerics
        .intersection(CharacterSet(charactersIn: Unicode.Scalar(0) ..< Unicode.Scalar(128)))
    allowed.insert(charactersIn: "-_.!~*'()")
    return "/config/" + path.map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }
        .joined(separator: "/")
}

/// Sets the value at path with one PUT at the first key the config lacks, because Caddy's PUT needs the parent to exist.
private func putPath(_ config: Json, _ path: [String], _ value: Json, _ planLine: String) -> AdminOp {
    var missing = 0
    while missing < path.count, config.value(at: Array(path[...missing])) != nil {
        missing += 1
    }
    var body = value
    for key in path.dropFirst(missing + 1).reversed() {
        body = .object([(key, body)])
    }
    return AdminOp(
        method: "PUT",
        path: adminConfigPath(Array(path.prefix(missing + 1))),
        body: body,
        planLine: planLine,
    )
}

/// First place in the array at path, or a new array.
private func putFirst(_ config: Json, _ path: [String], _ item: Json, _ planLine: String) -> AdminOp {
    config.value(at: path)?.items != nil
        ? AdminOp(method: "PUT", path: adminConfigPath(path + ["0"]), body: item, planLine: planLine)
        : putPath(config, path, .array([item]), planLine)
}

/// The ops that bring devsite's objects in config up to date, in the order they run. Each request is planned against the config the ops before it leave, so a later request never recreates a parent an earlier one made.
func planOps(_ config: Json?, _ objects: DevsiteObjects) -> [AdminOp] {
    // Caddy answers null for a config it does not have yet; the ops build one from nothing.
    var planner = OpsPlanner(current: config.flatMap { $0 == .null ? nil : $0 } ?? .object([]))
    planner.planServers(objects)
    planner.planTls(objects)
    return planner.ops
}

/// The ops so far, and the config they leave, which each later op is planned against.
private struct OpsPlanner {
    var current: Json
    var ops: [AdminOp] = []

    mutating func push(_ request: AdminOp) {
        ops.append(request)
        current = applyOp(current, request)
    }

    /// A tagged object anywhere is devsite's: replaced by tag when it differs, wherever the user moved it. An untagged one is the user's: add plans the op that adds devsite's beside it, or nil to leave it.
    mutating func upsert(_ tag: String, _ object: Json, _ what: String, add: (Json, Json) -> AdminOp?) {
        let want = tagged(tag, object)
        if let live = findTagged(current, tag) {
            if live != want {
                push(AdminOp(method: "PATCH", path: "/id/\(tag)", body: want, planLine: "replaces \(what) (\(tag))"))
            }
        } else if let request = add(current, want) {
            push(request)
        }
    }

    /// devsite's route and error route first in each server on 443, or in a server devsite adds. A server devsite added keeps devsite's route wherever the user points its listen.
    mutating func planServers(_ objects: DevsiteObjects) {
        let servers = current.value(at: ["apps", "http", "servers"])?.fields ?? []
        let on443 = servers.filter { listensOn443($0.value) }.map(\.key)
        let targets = on443.isEmpty && servers.contains { $0.key == devsiteServer } ? [devsiteServer] : on443
        if targets.isEmpty {
            let server = Json.object([
                ("listen", .array([.string(":443")])),
                ("routes", .array([tagged(routeTag(devsiteServer), objects.route)])),
                ("errors", .object([("routes", .array([tagged(errorsTag(devsiteServer), objects.errors)]))])),
            ])
            push(putPath(
                current, ["apps", "http", "servers", devsiteServer], server,
                "adds a server \(devsiteServer) that listens on :443, with devsite's route",
            ))
        }
        let page = "the \"devsite node not running\" page"
        for name in targets {
            let server = ["apps", "http", "servers", name]
            upsert(routeTag(name), objects.route, "devsite's route in server \(name)") { config, want in
                putFirst(config, server + ["routes"], want, "adds devsite's route first in server \(name)")
            }
            upsert(errorsTag(name), objects.errors, "\(page) in server \(name)") { config, want in
                putFirst(
                    config, server + ["errors", "routes"], want,
                    "adds \(page) first in the error routes of server \(name)",
                )
            }
        }
    }

    /// The TLS policy first, and the ask. An ask of the user's own stays, as the Caddyfile path keeps a user's on_demand_tls block.
    mutating func planTls(_ objects: DevsiteObjects) {
        upsert(policyTag, objects.policy, "devsite's TLS policy") { config, want in
            putFirst(
                config, ["apps", "tls", "automation", "policies"], want,
                "adds devsite's TLS policy first: Caddy's own CA signs each devsite name at its first visit",
            )
        }
        let ask = ["apps", "tls", "automation", "on_demand"]
        upsert(askTag, objects.ask, "devsite's on-demand ask") { config, want in
            config.value(at: ask) != nil ? nil : putPath(
                config, ask, want,
                "sets the on-demand ask: Caddy asks the devsite node before it signs a certificate",
            )
        }
    }
}

/// Swaps the first object tagged `tag`, depth first in document order, for `body`; false when none holds the tag.
private func swapTagged(_ node: inout Json, _ tag: String, _ body: Json) -> Bool {
    switch node {
    case var .object(fields):
        for index in fields.indices {
            if fields[index].value["@id"]?.text == tag, fields[index].value.fields != nil {
                fields[index].value = body
                node = .object(fields)
                return true
            }
            if swapTagged(&fields[index].value, tag, body) {
                node = .object(fields)
                return true
            }
        }
    case var .array(items):
        for index in items.indices {
            if items[index]["@id"]?.text == tag, items[index].fields != nil {
                items[index] = body
                node = .array(items)
                return true
            }
            if swapTagged(&items[index], tag, body) {
                node = .array(items)
                return true
            }
        }
    default:
        break
    }
    return false
}

/// Removes the first object tagged `tag`: a child of this node first, then one deeper, in document order; false when none holds the tag.
private func removeTagged(_ node: inout Json, _ tag: String) -> Bool {
    switch node {
    case var .object(fields):
        if let index = fields.firstIndex(where: { $0.value["@id"]?.text == tag }) {
            fields.remove(at: index)
            node = .object(fields)
            return true
        }
        for index in fields.indices where removeTagged(&fields[index].value, tag) {
            node = .object(fields)
            return true
        }
    case var .array(items):
        if let index = items.firstIndex(where: { $0["@id"]?.text == tag }) {
            items.remove(at: index)
            node = .array(items)
            return true
        }
        for index in items.indices where removeTagged(&items[index], tag) {
            node = .array(items)
            return true
        }
    default:
        break
    }
    return false
}

/// What a request does to a config, as Caddy's admin API does it: for a JSON file the setup or `uninstall` edits, and for the plan of the ops after it.
func applyOp(_ config: Json, _ request: AdminOp) -> Json {
    var next = config
    let tag = String(request.path.dropFirst("/id/".count))
    if request.method == "PATCH" {
        _ = swapTagged(&next, tag, request.body)
        return next
    }
    if request.method == "DELETE", request.path.hasPrefix("/id/") {
        _ = removeTagged(&next, tag)
        return next
    }
    let path = request.path.replacing(/^\/config\/?/, with: "").split(separator: "/").map {
        String($0).removingPercentEncoding ?? String($0)
    }
    guard let last = path.last else { return request.method == "DELETE" ? .null : request.body }
    _ = next.update(at: path.dropLast()[...]) { parent in
        if request.method == "DELETE" {
            switch parent {
            case var .object(fields):
                fields.removeAll { $0.key == last }
                parent = .object(fields)
            case var .array(items):
                if let index = Int(last), items.indices.contains(index) {
                    items.remove(at: index)
                }
                parent = .array(items)
            default:
                break
            }
        } else if case var .array(items) = parent, let index = Int(last) {
            items.insert(request.body, at: min(index, items.count))
            parent = .array(items)
        } else {
            parent.set(last, request.body)
        }
    }
    return next
}

/// The file keeps its own indent: a tab, a number of spaces, or none for a file on one line.
func formatLike(_ text: String, _ config: Json) -> String {
    let unit = text.firstMatch(of: /\n([ \t]+)\S/).map { String($0.1) }
    let indent = unit.map { $0.hasPrefix("\t") ? "\t" : String(repeating: " ", count: $0.count) }
    return config.stringify(indent: indent) + (text.hasSuffix("\n") ? "\n" : "")
}
