// The API on the node's own address: `GET /status`, `GET /peers`, `POST /peer-ports`, `POST /route`, `PUT /projects/<name>`, `POST /projects/<name>/stop`, and Caddy's certificate ask.
import DevsiteMachine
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
                let (core, port) = (core, jsonInt((json as? [String: Any])?["port"]))
                return afterChange(context: context) {
                    if let port {
                        core.markNotLive(name, port: port, because: "its dev server stopped")
                    }
                    return core.loop.makeSucceededVoidFuture()
                } answer: {
                    self.respondJson(context: context, head: head, status: .ok, core.project(name))
                }
            }
        }
        respondError(context: context, head: head, status: .notFound, "no \(head.method.rawValue) \(path)")
    }

    /// Caddy asks here before it signs a certificate for a name at its first TLS handshake, so a LAN host cannot make it sign one per name it sends. A name another machine knows passes too: the phone reaches every machine's projects through the main machine.
    private func tlsAllowed(context: ChannelHandlerContext, head: HTTPRequestHead, domain: String) {
        guard let asked = projectName(ofHost: domain) else {
            return respond(context: context, head: head, status: .forbidden, headers: [:], body: "")
        }
        if core.project(asked) != nil {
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

    /// A change to the records runs on the node's loop, and the answer goes out on the connection's loop after it.
    private func afterChange(
        context: ChannelHandlerContext, _ change: @escaping @Sendable () -> EventLoopFuture<Void>,
        answer: @escaping () -> Void,
    ) {
        core.loop.flatSubmit(change).hop(to: context.eventLoop).assumeIsolated().whenSuccess { answer() }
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
        let checks = core.loop.flatSubmit {
            EventLoopFuture.andAllComplete(core.state.projects.keys.map { core.checkLive($0) }, on: core.loop)
        }
        let promise = context.eventLoop.makePromise(of: (RouteState, Bool?).self)
        promise.completeWithTask { await (core.mainMachine.current, core.answersOnTailnet()) }
        checks.hop(to: context.eventLoop).and(promise.futureResult).assumeIsolated()
            .whenComplete { result in
                let (route, answers) = (try? result.get().1) ?? (.unknown(why: "the route is not read yet"), nil)
                let name = core.tailnet?.name ?? ""
                let body = Status(
                    version: devsiteVersion, pid: Int(getpid()),
                    runtime: Bundle.main.executablePath ?? CommandLine.arguments[0],
                    answersOnTailnet: answers, projects: core.projects,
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
        let pid = jsonInt(fields["pid"]).flatMap { $0 > 0 ? $0 : nil }
        let env = npmEnv(of: fields["env"])
        let core = core
        let promise = context.eventLoop.makePromise(of: Registered.self)
        promise.completeWithTask {
            if let elsewhere = await core.liveElsewhere(name) {
                return .elsewhere(elsewhere)
            }
            guard let pid else { return .found(nil) }
            return await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: .found(findStartCommand(pid: pid, env: env)))
                }
            }
        }
        // The state changes once the start command is found, so another request's change made during the wait is not lost.
        promise.futureResult.assumeIsolated().whenSuccess { registered in
            guard case let .found(startCommand) = registered else {
                if case let .elsewhere(text) = registered {
                    self.respondError(context: context, head: head, status: .conflict, text)
                }
                return
            }
            let projectVersion = fields["devsiteVersion"] as? String ?? ""
            let project = Project(
                project: fields["project"] as? String ?? name, port: port, folder: folder, machine: core.machine,
                live: true,
                lastUsed: moment(Date()), devsiteVersion: projectVersion,
                startCommand: startCommand, process: pid.flatMap { DevServerProcess(pid: $0) },
            )
            let first = NIOLockedValueBox<Project?>(nil)
            self.afterChange(context: context) {
                let saved = core.register(name, project)
                first.withLockedValue { $0 = core.state.earlier[name]?.last }
                return saved
            } answer: {
                let headers = self.headers(forStartOf: projectVersion, first: first.withLockedValue { $0 })
                self.respondJson(context: context, head: head, status: .ok, core.project(name), headers: headers)
            }
        }
    }
}

extension RequestHandler {
    /// What `bun dev` tells its user after a start. first: the dev server that gets the name back when this one ends.
    private func headers(forStartOf projectVersion: String, first: Project?) -> HTTPHeaders {
        var headers = HTTPHeaders()
        // The node's version, so `bun dev` says the node updates now (ADR 0008).
        if core.startUpdateCheck(forProjectVersion: projectVersion) {
            headers.add(name: "devsite-update", value: devsiteVersion)
        }
        // Percent-encoded, as a header holds ASCII only.
        if let path = (first?.folder).map(core.shownFolder)?
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        {
            headers.add(name: "devsite-also-in", value: path)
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

private enum Registered: Sendable {
    /// The name is live on another machine: the start is refused with this text.
    case elsewhere(String)
    case found(StartCommand?)
}

/// The answer to `GET /status`, in the shape `init` and `doctor` read. answersOnTailnet: whether a call from this machine to the node on its Tailscale IP gets the node's answer, which the macOS firewall check reads; absent with no Tailscale IP. tailnetName: the name Tailscale gives this machine, absent with no tailnet.
struct Status: Encodable {
    let version: String
    let pid: Int
    let runtime: String
    let answersOnTailnet: Bool?
    let projects: [String: Project]
    let tailnetListeners: [TailnetListener]
    let route: RouteState
    let tailnetName: String?
}

/// A machine of `GET /peers`: the states askPeer names, with sameProtocol for a node that answered, and blocked for a node that gave no answer on a machine that is up (#126). port: the port the call went to. programOnUpMachine: another program gave an HTTP answer on a machine that answers `tailscale ping` (#171).
struct PeerState: Encodable, Sendable {
    let machine: String
    let ip: String
    let port: Int
    let state: String
    /// For other-protocol: the number the node named, nil when it is no number.
    let otherProtocol: Int??
    let programOnUpMachine: Bool?

    private enum Keys: String, CodingKey {
        case machine, ip, port, state, programOnUpMachine
        case otherProtocol = "protocol"
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(machine, forKey: .machine)
        try fields.encode(ip, forKey: .ip)
        try fields.encode(port, forKey: .port)
        try fields.encode(state, forKey: .state)
        if let otherProtocol {
            try fields.encode(otherProtocol, forKey: .otherProtocol)
        }
        try fields.encodeIfPresent(programOnUpMachine, forKey: .programOnUpMachine)
    }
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
                    func listed(_ state: String, _ other: Int?? = nil, program: Bool? = nil) -> (Int, PeerState) {
                        (index, PeerState(
                            machine: peer.machine, ip: peer.ip, port: port, state: state, otherProtocol: other,
                            programOnUpMachine: program,
                        ))
                    }
                    // An HTTP answer comes from another program, never from a firewall, which closes the connection.
                    let program = if case .notANode(http: true) = answer {
                        true
                    } else {
                        false
                    }
                    if silence == .blocked {
                        return program ? listed("not-a-node", program: true) : listed("blocked")
                    }
                    switch answer {
                    case let .otherProtocol(number): return listed("other-protocol", .some(number))
                    case .answer: return listed("same-protocol")
                    case .denied: return listed("denied")
                    case .refused: return listed("refused")
                    case .timeout: return listed("timeout")
                    case .notANode: return listed("not-a-node")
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
            try await loop.flatSubmit { self.keepPeerPort(peer.ip, port) }.get()
        }
        return (.ok, [String: String]())
    }
}
