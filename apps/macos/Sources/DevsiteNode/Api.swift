// The API on the node's own address: `GET /status`, `GET /peers`, `POST /peer-ports`, `POST /route`, `PUT /projects/<name>`, `POST /projects/<name>/stop`, and Caddy's certificate ask.
import DevsiteMachine
import DevsiteMainMachine
import DevsiteNodeApi
import DevsitePeers
import DevsiteProjects
import Foundation
import NIOHTTP1

struct ApiAnswer: Sendable {
    let status: HTTPResponseStatus
    var headers = HTTPHeaders()
    var body = ""

    /// An answer with no body.
    init(_ status: HTTPResponseStatus) {
        self.status = status
    }

    init(_ status: HTTPResponseStatus, _ json: some Encodable, headers: HTTPHeaders) {
        self.status = status
        self.headers = headers
        self.headers.add(name: "content-type", value: "application/json")
        body = jsonText(json)
    }

    init(_ status: HTTPResponseStatus, _ json: some Encodable) {
        self.init(status, json, headers: [:])
    }

    init(_ status: HTTPResponseStatus, error: String) {
        self.init(status, ["error": error])
    }
}

struct Api: Sendable {
    /// The node's port on 127.0.0.1.
    let ownPort: Int
    let env: [String: String]
    let projects: Projects
    let names: LiveNames
    let tailnet: TailnetReader
    let caller: PeerCaller
    let listeners: PeerListeners
    let mainMachine: MainMachine
    /// Starts the updater's check at once; nil in a build with no updater.
    let checkForUpdate: (@Sendable () -> Void)?

    /// The API answers only a request sent to the node's own address, so a web page that rebinds its DNS name to 127.0.0.1 reaches none of it. A browser sends an Origin header with every cross-site POST, and the clients (the CLI, the Vite plugin, Caddy's ask) send none, so a web page cannot mark a project not live either.
    func takes(_ head: HTTPRequestHead) -> Bool {
        let host = head.headers.first(name: "host")
        return (host == "127.0.0.1:\(ownPort)" || host == "localhost:\(ownPort)") && !head.headers
            .contains(name: "origin")
    }

    /// body: nil when it was too large.
    func answer(_ head: HTTPRequestHead, body: Data?) async -> ApiAnswer {
        do {
            return try await route(head, body: body)
        } catch {
            logError("\(head.method.rawValue) \(head.uri): \(error)")
            return ApiAnswer(.internalServerError, error: "internal error")
        }
    }

    private func route(_ head: HTTPRequestHead, body: Data?) async throws -> ApiAnswer {
        let (path, query) = splitUri(head.uri)
        let parts = path.split(separator: "/").map(String.init)
        let fields = body.flatMap {
            try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) as? [String: Any]
        }
        if head.method == .GET, path == "/status" {
            return await status()
        }
        if head.method == .GET, path == "/peers" {
            return await ApiAnswer(.ok, caller.states(of: tailnet.read()?.peers ?? []))
        }
        if head.method == .POST, path == "/peer-ports" {
            return try await savePeerPort(fields)
        }
        // init calls it once it stored the OAuth client secret, so the node reads the route at once.
        if head.method == .POST, path == "/route" {
            return await ApiAnswer(.ok, mainMachine.settleNow())
        }
        if head.method == .GET, path == "/tls-allowed" {
            return await tlsAllowed(domain: query["domain"] ?? "")
        }
        if parts.first == "projects", parts.count >= 2, isName(parts[1]) {
            let name = parts[1].lowercased()
            if head.method == .PUT, parts.count == 2 {
                return try await register(name, fields)
            }
            if head.method == .POST, parts.count == 3, parts[2] == "stop" {
                if let port = jsonInt(fields?["port"]) {
                    try await projects.stop(name, port: port).get()
                }
                return ApiAnswer(.ok, projects[name])
            }
        }
        return ApiAnswer(.notFound, error: "no \(head.method.rawValue) \(path)")
    }

    /// Caddy asks here before it signs a certificate for a name at its first TLS handshake, so a LAN host cannot make it sign one per name it sends. A name another machine knows passes too: the phone reaches every machine's projects through the main machine.
    private func tlsAllowed(domain: String) async -> ApiAnswer {
        guard let asked = projectName(ofHost: domain), await names.isKnown(asked) else { return ApiAnswer(.forbidden) }
        return ApiAnswer(.ok)
    }

    private func status() async -> ApiAnswer {
        let net = tailnet.last
        let ips = net?.ips ?? []
        async let current = mainMachine.current
        async let answered = listeners.answerCalls(on: ips)
        async let checked: Void? = try? projects.checkAllLive().get()
        let (routeState, answersOnTailnet, _) = await (current, answered, checked)
        let name = net?.name ?? ""
        return ApiAnswer(.ok, Status(
            version: devsiteVersion, pid: Int(getpid()), projects: projects.all,
            runtime: Bundle.main.executablePath ?? CommandLine.arguments[0],
            answersOnTailnet: answersOnTailnet,
            tailnetListeners: listeners.addresses(on: ips), route: routeState,
            tailnetName: name.isEmpty ? nil : name,
        ))
    }

    private func register(_ name: String, _ fields: [String: Any]?) async throws -> ApiAnswer {
        guard let fields, let port = jsonInt(fields["port"]), isPort(port), let folder = fields["folder"] as? String
        else { return ApiAnswer(.badRequest, error: "the body needs a port (1-65535) and a folder") }
        let devServer = DevServerStart(
            project: fields["project"] as? String ?? name, port: port, folder: folder,
            devsiteVersion: fields["devsiteVersion"] as? String ?? "",
            pid: jsonInt(fields["pid"]).flatMap { $0 > 0 ? $0 : nil },
            npmEnv: (fields["env"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String },
        )
        switch try await names.start(name, devServer) {
        case let .elsewhere(text): return ApiAnswer(.conflict, error: text)
        case let .started(started): return ApiAnswer(.ok, started.project, headers: headers(for: started))
        }
    }

    /// What `bun dev` tells its user after a start.
    private func headers(for started: Started) -> HTTPHeaders {
        var tips = HTTPHeaders()
        // A project with a newer devsite starts the check for an update.
        if let checkForUpdate, isOlder(devsiteVersion, started.project.devsiteVersion) {
            checkForUpdate()
            tips.add(name: updateHeader, value: devsiteVersion)
        }
        if let path = (started.earlier?.folder).map({ shownDir(env, $0) })?
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        {
            tips.add(name: alsoInHeader, value: path)
        }
        return tips
    }

    /// From `init --peer-port`, for a machine whose node cannot tell this one its port, as every port it could tell from is taken on this machine's Tailscale IP (#171). check: only the answer, for `init --dry-run`.
    private func savePeerPort(_ fields: [String: Any]?) async throws -> ApiAnswer {
        guard let port = jsonInt(fields?["port"]), isPort(port) else {
            return ApiAnswer(.badRequest, error: "\(jsString(fields?["port"])) is not a port (1-65535)")
        }
        let machine = fields?["machine"]
        let named = machine as? String
        guard let peer = await tailnet.read()?.machines.first(where: { $0.machine == named }) else {
            return ApiAnswer(
                .badRequest, error: "Tailscale lists no machine of your user named \(jsString(machine))",
            )
        }
        let check = (fields?["check"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue }
        if check != true {
            try await caller.keepPort(port, of: peer.ip)
        }
        return ApiAnswer(.ok, [String: String]())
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
