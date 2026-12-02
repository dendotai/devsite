// The API on the node's own address: `GET /status`, `PUT /projects/<name>`, `POST /projects/<name>/stop`, and Caddy's certificate ask. The peer routes come with #190.
import Foundation
import NIOCore
import NIOHTTP1

extension RequestHandler {
    func respondJson(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        status: HTTPResponseStatus,
        _ body: some Encodable,
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let text = (try? encoder.encode(body)).flatMap { String(bytes: $0, encoding: .utf8) } ?? "null"
        respond(context: context, head: head, status: status, headers: ["content-type": "application/json"], body: text)
    }

    func respondError(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        status: HTTPResponseStatus,
        _ error: String,
    ) {
        respondJson(context: context, head: head, status: status, ["error": error])
    }

    func answerApi(context: ChannelHandlerContext, head: HTTPRequestHead, body: ByteBuffer?) {
        let (path, query) = splitUri(head.uri)
        let parts = path.split(separator: "/").map(String.init)
        let json = body.flatMap { body in
            try? JSONSerialization.jsonObject(with: Data(body.readableBytesView), options: .fragmentsAllowed)
        }
        if head.method == .GET, path == "/status" {
            return status(context: context, head: head)
        }
        // Caddy asks here before it signs a certificate for a name at its first TLS handshake, so a LAN host cannot make it sign one per name it sends.
        if head.method == .GET, path == "/tls-allowed" {
            let asked = projectName(ofHost: query["domain"] ?? "")
            let known = asked.map { core.state.projects[$0] != nil } ?? false
            return respond(
                context: context,
                head: head,
                status: known ? .ok : .forbidden,
                headers: [:],
                body: "",
            )
        }
        if parts.first == "projects", parts.count >= 2, isName(parts[1]) {
            let name = parts[1].lowercased()
            if head.method == .PUT, parts.count == 2 {
                return register(
                    context: context,
                    head: head,
                    name: name,
                    body: json,
                )
            }
            if head.method == .POST, parts.count == 3, parts[2] == "stop" {
                if let port = jsonInt((json as? [String: Any])?["port"]) {
                    core.markNotLive(name, port: port)
                }
                return respondJson(context: context, head: head, status: .ok, core.state.projects[name])
            }
        }
        respondError(context: context, head: head, status: .notFound, "no \(head.method.rawValue) \(path)")
    }

    private func status(context: ChannelHandlerContext, head: HTTPRequestHead) {
        let checks = core.state.projects.keys.map { core.checkLive($0) }
        EventLoopFuture.andAllComplete(checks, on: core.loop).assumeIsolated().whenComplete { _ in
            let body = Status(
                version: devsiteVersion, pid: Int(getpid()),
                runtime: Bundle.main.executablePath ?? CommandLine.arguments[0],
                projects: self.core.state.projects, tailnetListeners: [],
                route: Route(role: "unknown", why: "the route is not read yet"),
            )
            self.respondJson(context: context, head: head, status: .ok, body)
        }
    }

    private func register(context: ChannelHandlerContext, head: HTTPRequestHead, name: String, body: Any?) {
        guard let fields = body as? [String: Any], let port = jsonInt(fields["port"]), isPort(port),
              let folder = fields["folder"] as? String
        else {
            return respondError(
                context: context,
                head: head,
                status: .badRequest,
                "the body needs a port (1-65535) and a folder",
            )
        }
        let pid = jsonInt(fields["pid"]).flatMap { $0 > 0 ? $0 : nil }
        let env = npmEnv(of: fields["env"])
        let promise = core.loop.makePromise(of: StartCommand?.self)
        if let pid {
            DispatchQueue.global().async { promise.succeed(findStartCommand(pid: pid, env: env)) }
        } else {
            promise.succeed(nil)
        }
        // The state changes once the start command is found, so another request's change made during the wait is not lost.
        promise.futureResult.assumeIsolated().whenSuccess { startCommand in
            self.core.register(name, Project(
                project: fields["project"] as? String ?? name, port: port, folder: folder, mac: self.core.mac,
                live: true,
                lastUsed: daysAgo(0), devsiteVersion: fields["devsiteVersion"] as? String ?? "",
                startCommand: startCommand,
            ))
            self.respondJson(context: context, head: head, status: .ok, self.core.state.projects[name])
        }
    }
}

func splitUri(_ uri: String) -> (String, [String: String]) {
    let components = URLComponents(string: uri)
    var query: [String: String] = [:]
    for item in components?.queryItems ?? [] where query[item.name] == nil {
        query[item.name] = item.value ?? ""
    }
    return (components?.path ?? uri, query)
}

struct Route: Encodable {
    let role: String
    let why: String
}

/// The answer to `GET /status`, in the shape `init` and `doctor` read.
struct Status: Encodable {
    let version: String
    let pid: Int
    let runtime: String
    let projects: [String: Project]
    let tailnetListeners: [String]
    let route: Route
}
