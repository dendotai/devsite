// The node (ADR 0005, ADR 0006): the devsite server that stays on, one per Mac. Caddy proxies every `*.internal` and `*.localhost` request here, and the node sends it to the project's dev server or answers the offline page; clients register projects through its API on the same port. The peers, the relay, and the main Mac come with #190, so this node runs as the TypeScript node does before Tailscale connects.
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// The program's version: the app's Info.plist holds it in a release (apps/macos/build.sh); outside the app, the npm package's version on `dev`.
let devsiteVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

/// A registration is a few hundred bytes; the cap keeps a stray client from filling the node's memory.
let maxBody = 64 * 1024

/// Everything the node knows. Every channel runs on one event loop, so the state needs no lock: each use is on that loop.
final class NodeCore: @unchecked Sendable {
    let loop: EventLoop
    let env: [String: String]
    let file: String
    let mac: String
    var state: NodeState
    /// The port the loopback listener binds; it differs from the port asked for only when that is 0.
    var boundPort = 0

    init(loop: EventLoop, env: [String: String]) {
        self.loop = loop
        self.env = env
        file = stateFile(env)
        state = readState(file)
        var name = [CChar](repeating: 0, count: 256)
        gethostname(&name, name.count)
        let host = name.withUnsafeBufferPointer { $0.baseAddress.flatMap(String.init(validatingCString:)) } ?? ""
        mac = host.hasSuffix(".local") ? String(host.dropLast(".local".count)) : host
        if removeUnused(&state) {
            save()
        }
    }

    func save() {
        do { try writeState(file, state) } catch { logError("cannot write \(file): \(error)") }
    }

    /// A start of a project's dev server. A port the OS gave a dead dev server can go to the next one, so the project that held it is no longer live.
    func register(_ name: String, _ project: Project) {
        for (other, var held) in state.projects where held.port == project.port {
            held.live = false
            state.projects[other] = held
        }
        state.projects[name] = project
        _ = removeUnused(&state)
        save()
    }

    /// A dev server that stopped with no stop request (Ctrl-C, a crash) is found here, at the first request that cannot reach it.
    func markNotLive(_ name: String, port: Int) {
        guard var project = state.projects[name], project.live, project.port == port else { return }
        project.live = false
        state.projects[name] = project
        save()
    }

    var home: String {
        userHome(env)
    }

    func shownFolder(_ folder: String) -> String {
        folder == home || folder.hasPrefix("\(home)/") ? "~" + folder.dropFirst(home.count) : folder
    }

    func lastRun(_ name: String) -> LastRun? {
        guard let here = state.projects[name] else { return nil }
        return LastRun(
            project: here.project, folder: here.folder, mac: here.mac, live: here.live, lastUsed: here.lastUsed,
            startLine: here.startCommand.map { startLine(of: $0, shown: shownFolder) },
        )
    }

    /// The node has no list of the other machines until #190 reads the tailnet, and a .localhost name never goes to another machine.
    func noList(host: String) -> Bool {
        host.lowercased().wholeMatch(of: /.*\.internal(:\d+)?/) != nil
    }

    func offlineResponse(host: String, name: String) -> (HTTPResponseHead, String) {
        let run = lastRun(name)
        let noList = noList(host: host)
        var headers = HTTPHeaders()
        headers.add(name: "content-type", value: "text/html; charset=utf-8")
        headers.add(name: "cache-control", value: "no-store")
        let head = HTTPResponseHead(
            version: .http1_1,
            status: .init(statusCode: offlineStatus(run, noList: noList)),
            headers: headers,
        )
        return (head, renderOfflinePage(host: host, run: run, noList: noList))
    }

    /// Whether a dev server listens on the port: a connect with a short limit.
    func probe(_ port: Int) -> EventLoopFuture<Bool> {
        ClientBootstrap(group: loop)
            .connectTimeout(.milliseconds(300))
            .connect(host: "127.0.0.1", port: port)
            .flatMap { channel in channel.close().map { true } }
            .recover { _ in false }
    }

    /// A live project whose dev server does not answer is no longer live.
    func checkLive(_ name: String) -> EventLoopFuture<Void> {
        guard let project = state.projects[name], project.live else { return loop.makeSucceededVoidFuture() }
        return probe(project.port).assumeIsolated().map { answers in
            if !answers {
                self.markNotLive(name, port: project.port)
            }
        }.nonisolated()
    }
}

/// A JSON integer, never a boolean, which JSONSerialization also reads as a number.
func jsonInt(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number as? Int
}

/// The listener on 127.0.0.1, until the process ends.
public final class RunningNode: Sendable {
    /// The port the OS gave when the node asked for 0.
    public let port: Int
    let channel: Channel

    init(port: Int, channel: Channel) {
        self.port = port
        self.channel = channel
    }

    /// Blocks until the listener closes.
    public func wait() throws {
        try channel.closeFuture.wait()
    }
}

/// Why the node could not start.
public enum NodeError: Error {
    /// Another program listens on the port.
    case portTaken(Int)
}

/// Loads the state and listens on 127.0.0.1 at the port; 0 takes one the OS gives.
public func startNode(port: Int, env: [String: String]) throws -> RunningNode {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let core = NodeCore(loop: group.next(), env: env)
    let bootstrap = ServerBootstrap(group: group)
        .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                let ops = channel.pipeline.syncOperations
                try ops.addHandler(HTTPResponseEncoder(), name: "encoder")
                try ops.addHandler(
                    ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), name: "decoder",
                )
                // A pipelined request waits for the answer before it, and a request that does not parse gets a 400, as from the TypeScript node.
                try ops.addHandler(HTTPServerPipelineHandler(), name: "pipelining")
                try ops.addHandler(HTTPServerProtocolErrorHandler(), name: "errors")
                try ops.addHandler(RequestHandler(core: core), name: "requests")
            }
        }
    let channel: Channel
    do {
        channel = try bootstrap.bind(host: "127.0.0.1", port: port).wait()
    } catch let error as IOError where error.errnoCode == EADDRINUSE {
        throw NodeError.portTaken(port)
    }
    let bound = channel.localAddress?.port ?? port
    try core.loop.submit { core.boundPort = bound }.wait()
    return RunningNode(port: bound, channel: channel)
}
