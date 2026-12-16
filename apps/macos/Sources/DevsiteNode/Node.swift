// The node (ADR 0005, ADR 0006): the devsite server that stays on, one per machine. Caddy proxies every `*.internal` and `*.localhost` request here, and the node sends it to the project's dev server, relays it to the machine where the name is live, or answers the offline page; clients register projects through its API on the same port.
import DevsiteForwarding
import DevsiteMachine
import DevsiteNodeApi
import DevsiteProjects
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// A registration is a few hundred bytes; the cap keeps a stray client from filling the node's memory.
let maxBody = 64 * 1024

/// The parts of the node. The browser connections run on one loop per core (#273). What the async work of the tailnet also reads sits in a lock.
final class NodeCore: @unchecked Sendable {
    let env: [String: String]
    let projects: Projects
    private let boundPortBox = NIOLockedValueBox(0)

    /// The port the loopback listener binds; it differs from the port asked for only when that is 0.
    var boundPort: Int {
        get { boundPortBox.withLockedValue { $0 } }
        set { boundPortBox.withLockedValue { $0 = newValue } }
    }

    let tailnetBox = NIOLockedValueBox<Tailnet?>(nil)
    let peerPorts: PeerPorts
    let caller: PeerCaller
    let mainMachine: MainMachine
    let forwarder: Forwarder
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

    /// loop: the loop of the projects' state and of the count of each dev server's connections, which carries no browser connection (#278).
    init(loop: EventLoop, env: [String: String]) {
        self.env = env
        forwarder = Forwarder(loop: loop, env: env)
        projects = Projects(loop: loop, env: env, forwarder: forwarder)
        peerPorts = PeerPorts(projects.savedPorts.peers)
        caller = PeerCaller(ports: peerPorts) { [projects, peerPorts] in
            projects.savePeerPorts(peerPorts)
        }
        let lastRead = tailnetBox
        mainMachine = MainMachine(env: env, tailnet: { lastRead.withLockedValue { $0 } }, caller: caller)
    }

    /// The newest run of a name, from this machine's state or another machine's node.
    func lastRun(_ name: String, others: [PeerRecord]) -> LastRun? {
        var newest = projects[name].map { here in
            LastRun(
                project: here.project, folder: here.folder, machine: here.machine, live: here.live,
                lastUsed: here.lastUsed,
                startLine: projects.startLine(of: here),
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
}

/// A JSON integer, never a boolean, which JSONSerialization also reads as a number.
func jsonInt(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number as? Int
}

/// The listener on 127.0.0.1, until the process ends.
package final class RunningNode: Sendable {
    /// The port the OS gave when the node asked for 0.
    package let port: Int
    let channel: Channel
    private let core: NodeCore

    init(port: Int, channel: Channel, core: NodeCore) {
        self.port = port
        self.channel = channel
        self.core = core
    }

    /// Runs the main thread's run loop, where macOS posts sleep and wake, until SIGTERM or SIGINT: the node then tells the nodes that follow it that it is going, and the process ends.
    package func run() -> Never {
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
    package func stop(exitCode: Int32) {
        guard stopping.withLockedValue({ let first = !$0
            $0 = true
            return first
        }) else { return }
        stopSleepListener()
        let stopped = core
        let done = DispatchSemaphore(value: 0)
        Task {
            async let told: Void = stopped.mainMachine.close()
            async let saved: Void = stopped.projects.saved()
            _ = await (told, saved)
            done.signal()
        }
        // A going that hangs does not keep the process.
        _ = done.wait(timeout: .now() + 2)
        exit(exitCode)
    }
}

/// The node's exit code after an update: not 0, so the agent's `KeepAlive` starts the new node.
package let updatedExitCode: Int32 = 75

/// Why the node could not start.
package enum NodeError: Error {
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
package func startNode(
    port: Int,
    peerPort: Int?,
    env: [String: String],
    updater: (any NodeUpdater)?,
) throws -> RunningNode {
    // A page's burst parses and writes on every core; the projects' state has a loop with no connection on it.
    let group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
    let core = NodeCore(loop: projectsGroup.next(), env: env)
    if let updater {
        core.checkForUpdate = { Task { @MainActor in updater.checkNow() } }
    }
    // Read before the first request: with no list of the other machines, a name live on one of them would get the offline page.
    let net = blocking { await readTailnet(env: env) }
    blocking { await core.projects.saved() }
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
    let every = env.devsite.tailnetRefresh ?? Double(tailnetRefreshMilliseconds) / 1000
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

/// The loop of the projects' state, for as long as the process runs.
private let projectsGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)

/// The signal sources live as long as the process.
private let signalSources = NIOLockedValueBox<[DispatchSourceSignal]>([])

/// A second signal while the node stops does nothing.
private let stopping = NIOLockedValueBox(false)
