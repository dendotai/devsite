// The API on the node's own address: `GET /status`, `GET /peers`, `POST /peer-ports`, `POST /route`, `PUT /projects/<name>`, `POST /projects/<name>/stop`, and Caddy's certificate ask.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteProjects
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1

extension RequestHandler {
    func respondJson(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        status: HTTPResponseStatus,
        _ body: some Encodable,
    ) {
        respondJson(context: context, head: head, status: status, body, headers: [:])
    }

    func respondJson(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        status: HTTPResponseStatus,
        _ body: some Encodable,
        headers: HTTPHeaders,
    ) {
        var headers = headers
        headers.add(name: "content-type", value: "application/json")
        respond(context: context, head: head, status: status, headers: headers, body: jsonText(body))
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
        if head.method == .GET, path == "/peers" {
            return respondAfter(context: context, head: head) { core in await (.ok, core.peerStates()) }
        }
        if head.method == .POST, path == "/peer-ports" {
            let sent = body.map { Data($0.readableBytesView) }
            return respondAfter(context: context, head: head) { core in try await core.savePeerPort(sent) }
        }
        // init calls it once it stored the OAuth client secret, so the node reads the route at once.
        if head.method == .POST, path == "/route" {
            return respondAfter(context: context, head: head) { core in await (.ok, core.mainMachine.settleNow()) }
        }
        if head.method == .GET, path == "/tls-allowed" {
            return tlsAllowed(context: context, head: head, domain: query["domain"] ?? "")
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
                let port = jsonInt((json as? [String: Any])?["port"])
                let stopped = port.map { core.projects.stop(name, port: $0).hop(to: context.eventLoop) }
                (stopped ?? context.eventLoop.makeSucceededVoidFuture()).assumeIsolated().whenSuccess {
                    self.respondJson(context: context, head: head, status: .ok, self.core.projects[name])
                }
                return
            }
        }
        respondError(context: context, head: head, status: .notFound, "no \(head.method.rawValue) \(path)")
    }

    /// Caddy asks here before it signs a certificate for a name at its first TLS handshake, so a LAN host cannot make it sign one per name it sends. A name another machine knows passes too: the phone reaches every machine's projects through the main machine.
    private func tlsAllowed(context: ChannelHandlerContext, head: HTTPRequestHead, domain: String) {
        guard let asked = projectName(ofHost: domain) else {
            return respond(context: context, head: head, status: .forbidden, headers: [:], body: "")
        }
        if core.projects[asked] != nil {
            return respond(context: context, head: head, status: .ok, headers: [:], body: "")
        }
        let node = core
        let peers = node.tailnet?.peers ?? []
        let promise = context.eventLoop.makePromise(of: Bool.self)
        promise.completeWithTask { await !node.askPeersUntilLive(asked, peers).records.isEmpty }
        promise.futureResult.assumeIsolated().whenSuccess { known in
            self.respond(context: context, head: head, status: known ? .ok : .forbidden, headers: [:], body: "")
        }
    }

    /// An answer that waits on async work: the work runs in a task, and the answer goes out on the connection's loop.
    private func respondAfter(
        context: ChannelHandlerContext, head: HTTPRequestHead,
        _ work: @escaping @Sendable (NodeCore) async throws -> (HTTPResponseStatus, any Encodable & Sendable),
    ) {
        let core = core
        let promise = context.eventLoop.makePromise(of: (HTTPResponseStatus, any Encodable & Sendable).self)
        promise.completeWithTask { try await work(core) }
        promise.futureResult.assumeIsolated().whenComplete { result in
            switch result {
            case let .success((status, body)):
                self.respondJson(context: context, head: head, status: status, body)
            case let .failure(error):
                logError("\(head.method.rawValue) \(head.uri): \(error)")
                self.respondError(context: context, head: head, status: .internalServerError, "internal error")
            }
        }
    }

    private func status(context: ChannelHandlerContext, head: HTTPRequestHead) {
        let core = core
        let promise = context.eventLoop.makePromise(of: (RouteState, Bool?).self)
        promise.completeWithTask { await (core.mainMachine.current, core.answersOnTailnet()) }
        core.projects.checkAllLive().hop(to: context.eventLoop).and(promise.futureResult).assumeIsolated()
            .whenComplete { result in
                let (route, answers) = (try? result.get().1) ?? (.unknown(why: "the route is not read yet"), nil)
                let name = core.tailnet?.name ?? ""
                let body = Status(
                    version: devsiteVersion, pid: Int(getpid()), projects: core.projects.all,
                    runtime: Bundle.main.executablePath ?? CommandLine.arguments[0],
                    answersOnTailnet: answers,
                    tailnetListeners: core.tailnetListeners(), route: route,
                    tailnetName: name.isEmpty ? nil : name,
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
        let start = DevServerStart(
            project: fields["project"] as? String ?? name, port: port, folder: folder,
            devsiteVersion: fields["devsiteVersion"] as? String ?? "",
            pid: jsonInt(fields["pid"]).flatMap { $0 > 0 ? $0 : nil },
            npmEnv: (fields["env"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String },
        )
        let core = core
        let promise = context.eventLoop.makePromise(of: StartAnswer.self)
        promise.completeWithTask {
            if let elsewhere = await core.liveElsewhere(name) {
                return .elsewhere(elsewhere)
            }
            let started = try await core.projects.start(name, start).get()
            core.loggedOffline.withLockedValue { _ = $0.remove(name) }
            return .started(started)
        }
        promise.futureResult.assumeIsolated().whenSuccess { answer in
            switch answer {
            case let .elsewhere(text):
                self.respondError(context: context, head: head, status: .conflict, text)
            case let .started(started):
                self.respondJson(
                    context: context, head: head, status: .ok, started.project, headers: self.headers(for: started),
                )
            }
        }
    }
}

extension RequestHandler {
    /// What `bun dev` tells its user after a start.
    private func headers(for started: Started) -> HTTPHeaders {
        var headers = HTTPHeaders()
        if core.startUpdateCheck(forProjectVersion: started.project.devsiteVersion) {
            headers.add(name: updateHeader, value: devsiteVersion)
        }
        if let path = (started.earlier?.folder).map({ shownDir(core.env, $0) })?
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        {
            headers.add(name: alsoInHeader, value: path)
        }
        return headers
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

private enum StartAnswer: Sendable {
    /// The name is live on another machine: the start is refused with this text.
    case elsewhere(String)
    case started(Started)
}

/// A JSON value as JavaScript's String() writes it, for an error that names what the client sent: the answer stays word for word the one the TypeScript node gave, which the npm package's tests expect (#186).
private func jsString(_ value: Any?) -> String {
    switch value {
    case nil: "undefined"
    case is NSNull: "null"
    case let text as String: text
    case let number as NSNumber:
        CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : "\(number)"
    case is [Any]: (value as? [Any] ?? []).map { jsString($0) }.joined(separator: ",")
    default: "[object Object]"
    }
}

extension NodeCore {
    func peerStates() async -> [PeerState] {
        let net = await readTailnet(env: env)
        let caller = caller
        let env = env
        return await withTaskGroup(of: (Int, PeerState).self) { group in
            for (index, peer) in (net?.peers ?? []).enumerated() {
                group.addTask {
                    let (answer, silence) = await reachPeer(peer, "/hello", caller: caller, env: env)
                    let port = caller.portOf(peer)
                    func listed(_ state: PeerState.State) -> (Int, PeerState) {
                        (index, PeerState(machine: peer.machine, ip: peer.ip, port: port, state: state))
                    }
                    // An HTTP answer comes from another program, never from a firewall, which closes the connection.
                    let program = if case .notANode(http: true) = answer {
                        true
                    } else {
                        false
                    }
                    if silence == .blocked {
                        return listed(program ? .notANode(programOnUpMachine: true) : .blocked)
                    }
                    switch answer {
                    case let .otherProtocol(number): return listed(.otherProtocol(number))
                    case .answer: return listed(.sameProtocol)
                    case .denied: return listed(.denied)
                    case .refused: return listed(.refused)
                    case .timeout: return listed(.timeout)
                    case .notANode: return listed(.notANode(programOnUpMachine: false))
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// From `init --peer-port`, for a machine whose node cannot tell this one its port, as every port it could tell from is taken on this machine's Tailscale IP (#171). check: only the answer, for `init --dry-run`.
    func savePeerPort(_ body: Data?) async throws -> (HTTPResponseStatus, any Encodable & Sendable) {
        let fields = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        guard let port = jsonInt(fields?["port"]), isPort(port) else {
            return (.badRequest, ["error": "\(jsString(fields?["port"])) is not a port (1-65535)"])
        }
        let machine = fields?["machine"]
        let named = machine as? String
        guard let peer = await readTailnet(env: env)?.machines.first(where: { $0.machine == named }) else {
            return (.badRequest, ["error": "Tailscale lists no machine of your user named \(jsString(machine))"])
        }
        let check = (fields?["check"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue }
        if check != true {
            try await keepPeerPort(peer.ip, port)
        }
        return (.ok, [String: String]())
    }
}
