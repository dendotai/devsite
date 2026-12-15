// The node (ADR 0005, ADR 0006): the devsite server that stays on, one per machine. Caddy proxies every `*.internal` and `*.localhost` request here, and the node sends it to the project's dev server, relays it to the machine where the name is live, or answers the offline page; clients register projects through its API on the same port.
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// Caddy's one route proxies to this port, so it is fixed: the OS never assigns a port below 49152 on macOS.
public let nodePort = 47380

/// The program's version: the app's Info.plist holds it in a release (apps/macos/build.sh); outside the app, the npm package's version on `dev`.
public let devsiteVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

/// A registration is a few hundred bytes; the cap keeps a stray client from filling the node's memory.
let maxBody = 64 * 1024

/// How often the node reads its Tailscale IPs again and retries a taken port, as Tailscale can start after the node or get a new IP. DEVSITE_TAILNET_REFRESH_MS shortens it in tests.
public let tailnetRefreshMilliseconds = 10000

/// Everything the node knows. The browser connections run on one loop per core (#273); `state` changes and is read in full on `loop` alone, which carries no connection (#278), so it needs no lock, and a connection on another loop reads its projects from `projects`. What the async work of the tailnet also reads sits in a lock.
final class NodeCore: @unchecked Sendable {
    let loop: EventLoop
    let env: [String: String]
    let file: String
    let machine: String
    /// Each change is one assignment, so the other loops never read a change half made.
    var state: NodeState {
        didSet { publish() }
    }

    /// A copy of `state.projects` for the connections on the other loops.
    private let publishedProjects = NIOLockedValueBox<[String: Project]>([:])
    /// The connections to each live project's dev server, by its port.
    private let pools = NIOLockedValueBox<[Int: DevServerPool]>([:])
    /// The watch on each dev server's process. On the loop.
    var processWatches: [DevServerProcess: any DispatchSourceProcess] = [:]
    private let writes = DispatchQueue(label: "devsite.state")
    private let boundPortBox = NIOLockedValueBox(0)

    /// The port the loopback listener binds; it differs from the port asked for only when that is 0.
    var boundPort: Int {
        get { boundPortBox.withLockedValue { $0 } }
        set { boundPortBox.withLockedValue { $0 = newValue } }
    }

    /// The projects as `loop` last left them, from any thread.
    var projects: [String: Project] {
        publishedProjects.withLockedValue { $0 }
    }

    func project(_ name: String) -> Project? {
        publishedProjects.withLockedValue { $0[name] }
    }

    let tailnetBox = NIOLockedValueBox<Tailnet?>(nil)
    let peerPorts: PeerPorts
    let caller: PeerCaller
    let mainMachine: MainMachine
    let relay: Relay
    let livePeers = NIOLockedValueBox<[String: (peer: Peer, until: Date)]>([:])
    /// The names whose offline page went to the log since each was last live, as an open page of a stopped dev server asks again every second.
    let loggedOffline = NIOLockedValueBox<Set<String>>([])
    /// The question to the other machines in flight for each name, which every request for the name waits on.
    let lookups = NIOLockedValueBox<[String: Task<LiveLookup, Never>]>([:])
    /// The listener for other machines on each Tailscale IP, at the peer port or a fallback port.
    let listeners = NIOLockedValueBox<[String: PeerListener]>([:])
    /// A bind that fails is logged once per IP, as each refresh tries it again; the code stays for `GET /status`.
    let failedIps = NIOLockedValueBox<[String: String]>([:])
    let refreshing = NIOLockedValueBox(false)
    /// Whether another machine may hold a port other than the peer port for this node: true at the start, as an earlier run may have told one.
    let away = NIOLockedValueBox(true)
    /// Starts the updater's check at once; nil in a build with no updater. Set before the node listens.
    var checkForUpdate: (@Sendable () -> Void)?

    /// Whether the node started the check, for a project with a newer devsite.
    func startUpdateCheck(forProjectVersion projectVersion: String) -> Bool {
        guard let checkForUpdate, isOlder(devsiteVersion, projectVersion) else { return false }
        checkForUpdate()
        return true
    }

    init(loop: EventLoop, env: [String: String]) {
        self.loop = loop
        self.env = env
        file = stateFile(env)
        state = readState(file)
        let ports = PeerPorts(state.peerPorts)
        peerPorts = ports
        let saveLater = NIOLockedValueBox<(@Sendable () -> Void)?>(nil)
        caller = PeerCaller(ports: ports) { saveLater.withLockedValue { $0 }?() }
        let lastRead = tailnetBox
        mainMachine = MainMachine(env: env, tailnet: { lastRead.withLockedValue { $0 } }, caller: caller)
        relay = Relay(env: env)
        var name = [CChar](repeating: 0, count: 256)
        gethostname(&name, name.count)
        let host = name.withUnsafeBufferPointer { $0.baseAddress.flatMap(String.init(validatingCString:)) } ?? ""
        machine = host.hasSuffix(".local") ? String(host.dropLast(".local".count)) : host
        if removeUnused(&state) {
            save()
        }
        publish()
        saveLater.withLockedValue { save in
            save = { [weak self] in
                guard let self else { return }
                loop.execute { self.save() }
            }
        }
    }

    /// On the loop. The disk write runs on a queue of its own, one after another, so the file ends with the last change. The answer completes once this change is on disk.
    @discardableResult
    func save() -> EventLoopFuture<Void> {
        state.peerPorts = peerPorts.withLockedValue { $0 }
        let written = loop.makePromise(of: Void.self)
        let current = state
        writes.async { [file] in
            do { try writeState(file, current) } catch { logError("cannot write \(file): \(error)") }
            written.succeed()
        }
        return written.futureResult
    }

    /// Completes once every change made so far is on disk.
    func saved() async {
        try? await loop.submit {}.get()
        await withCheckedContinuation { done in writes.async { done.resume() } }
    }

    var home: String {
        userHome(env)
    }

    func shownFolder(_ folder: String) -> String {
        folder == home || folder.hasPrefix("\(home)/") ? "~" + folder.dropFirst(home.count) : folder
    }

    /// The newest run of a name, from this machine's state or another machine's node.
    func lastRun(_ name: String, others: [PeerRecord]) -> LastRun? {
        var newest = project(name).map { here in
            LastRun(
                project: here.project, folder: here.folder, machine: here.machine, live: here.live,
                lastUsed: here.lastUsed,
                startLine: here.startCommand.map { startLine(of: $0, shown: shownFolder) },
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

    /// The node has no list of the other machines while Tailscale is not running, and a .localhost name never goes to another machine.
    func noList(host: String) -> Bool {
        tailnet == nil && hostname(of: host.lowercased()).hasSuffix(".internal")
    }

    func offlineResponse(host: String, name: String, others: [PeerRecord]) -> (HTTPResponseHead, String) {
        let run = lastRun(name, others: others)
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

    /// The pool for the dev server on the port, made at its first request, from any thread.
    func pool(_ port: Int) -> DevServerPool {
        let idle = env["DEVSITE_DEV_SERVER_IDLE_MS"].flatMap(Int64.init)
            .map(TimeAmount.milliseconds) ?? devServerIdleTimeout
        return pools.withLockedValue { pools in
            if let pool = pools[port] {
                return pool
            }
            let pool = DevServerPool(port: port, loop: loop, idleTimeout: idle)
            // A request that read its project just before the port stopped gets a pool that takes no request.
            guard publishedProjects.withLockedValue({ $0.values.contains { $0.live && $0.port == port } }) else {
                pool.retire()
                return pool
            }
            pools[port] = pool
            return pool
        }
    }

    /// Publishes the projects to the other loops, and retires the pool of each port no live project uses: under the pools' lock both, so no request makes a pool for a port that just stopped.
    private func publish() {
        let current = state.projects
        let live = Set(current.values.filter(\.live).map(\.port))
        let retired = pools.withLockedValue { pools in
            publishedProjects.withLockedValue { $0 = current }
            let gone = pools.filter { !live.contains($0.key) }
            for port in gone.keys {
                pools[port] = nil
            }
            return gone.values
        }
        for pool in retired {
            pool.retire()
        }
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
    private let core: NodeCore

    init(port: Int, channel: Channel, core: NodeCore) {
        self.port = port
        self.channel = channel
        self.core = core
    }

    /// Runs the main thread's run loop, where macOS posts sleep and wake, until SIGTERM or SIGINT: the node then tells the nodes that follow it that it is going, and the process ends.
    public func run() -> Never {
        for signal in [SIGTERM, SIGINT] {
            Foundation.signal(signal, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signal, queue: .global())
            source.setEventHandler { self.stop(exitCode: 0) }
            source.resume()
            signalSources.withLockedValue { $0.append(source) }
        }
        // A port keeps the run loop running when no other source is on it.
        RunLoop.main.add(Port(), forMode: .default)
        while true {
            RunLoop.main.run()
        }
    }

    /// Tells the nodes that follow this one that it is going, and ends the process with the code. A second call while the node stops does nothing.
    public func stop(exitCode: Int32) {
        guard stopping.withLockedValue({ let first = !$0
            $0 = true
            return first
        }) else { return }
        stopSleepListener()
        let stopped = core
        let done = DispatchSemaphore(value: 0)
        Task {
            async let told: Void = stopped.mainMachine.close()
            async let saved: Void = stopped.saved()
            _ = await (told, saved)
            done.signal()
        }
        // A going that hangs does not keep the process.
        _ = done.wait(timeout: .now() + 2)
        exit(exitCode)
    }
}

/// The node's exit code after an update: not 0, so the agent's `KeepAlive` starts the new node.
public let updatedExitCode: Int32 = 75

/// Why the node could not start.
public enum NodeError: Error {
    /// Another program listens on the port.
    case portTaken(Int)
}

/// Waits on async work from a caller that is no task, as the start is.
private func blocking<T: Sendable>(_ work: @escaping @Sendable () async -> T) -> T {
    let result = NIOLockedValueBox<T?>(nil)
    let done = DispatchSemaphore(value: 0)
    Task {
        let value = await work()
        result.withLockedValue { $0 = value }
        done.signal()
    }
    done.wait()
    guard let value = result.withLockedValue({ $0 }) else {
        preconditionFailure("the task stores its value before it signals")
    }
    return value
}

/// The node's listener on 127.0.0.1 at the port (0 takes one the OS gives), with the bound port in `core`.
func listen(core: NodeCore, group: EventLoopGroup, port: Int) throws -> Channel {
    let channel = try ServerBootstrap(group: group)
        .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                let ops = channel.pipeline.syncOperations
                try ops.addHandler(HTTPResponseEncoder(), name: "encoder")
                try ops.addHandler(
                    ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), name: "decoder",
                )
                // A request that does not parse gets a 400, as from the TypeScript node.
                try ops.addHandler(HTTPServerProtocolErrorHandler(), name: "errors")
                try ops.addHandler(RequestHandler(core: core), name: "requests")
            }
        }
        .bind(host: "127.0.0.1", port: port).wait()
    core.boundPort = channel.localAddress?.port ?? port
    return channel
}

/// Loads the state, reads the tailnet, listens on 127.0.0.1 at the port (0 takes one the OS gives) and on this machine's Tailscale IPs at the peer port, and starts the updater when the build has one. Every machine's node listens for the other nodes at one port, the loopback port; peerPort differs from it only in tests.
@preconcurrency @MainActor
public func startNode(
    port: Int,
    peerPort: Int?,
    env: [String: String],
    updater: (any NodeUpdater)?,
) throws -> RunningNode {
    // A page's burst parses and writes on every core; the node's records have a loop with no connection on it.
    let group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
    let core = NodeCore(loop: recordsGroup.next(), env: env)
    if let updater {
        core.checkForUpdate = { Task { @MainActor in updater.checkNow() } }
    }
    // Read before the first request: with no list of the other machines, a name live on one of them would get the offline page.
    let net = blocking { await readTailnet(env: env) }
    try core.loop.submit { core.endStoppedProcesses() }.wait()
    blocking { await core.saved() }
    core.tailnetBox.withLockedValue { $0 = net }
    let channel: Channel
    do {
        channel = try listen(core: core, group: group, port: port)
    } catch let error as IOError where error.errnoCode == EADDRINUSE {
        throw NodeError.portTaken(port)
    }
    let bound = channel.localAddress?.port ?? port
    core.caller.peersAt = peerPort ?? bound
    blocking { await core.refresh() }
    blocking { await core.mainMachine.start() }
    let every = Double(env["DEVSITE_TAILNET_REFRESH_MS"].flatMap(Int.init) ?? tailnetRefreshMilliseconds) / 1000
    // Detached, so the refresh runs off the main thread, which the start runs on for the updater.
    Task.detached {
        while true {
            try? await Task.sleep(for: .seconds(every))
            await core.refresh()
        }
    }
    listenForSleep(env: env, mainMachine: core.mainMachine)
    watchBrewUpgrades(env: env)
    let node = RunningNode(port: bound, channel: channel, core: core)
    // Sparkle relaunches nothing after an install (ADR 0008).
    updater?.start(installing: { writeUpdateMarker(env) }, restart: { node.stop(exitCode: updatedExitCode) })
    return node
}

/// The loop of the node's records, for as long as the process runs.
private let recordsGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)

/// The signal sources live as long as the process.
private let signalSources = NIOLockedValueBox<[DispatchSourceSignal]>([])

/// A second signal while the node stops does nothing.
private let stopping = NIOLockedValueBox(false)

/// Release versions as semantic-release writes them: major.minor.patch.
public func isOlder(_ first: String, _ second: String) -> Bool {
    func parts(_ version: String) -> [Int] {
        version.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "-" }.prefix(3)
            .map { Int($0.prefix { $0.isNumber }) ?? 0 }
    }
    let (x, y) = (parts(first), parts(second))
    for i in 0 ..< 3 {
        let diff = (i < x.count ? x[i] : 0) - (i < y.count ? y[i] : 0)
        if diff != 0 {
            return diff < 0
        }
    }
    return false
}
