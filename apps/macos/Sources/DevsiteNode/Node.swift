// The node (ADR 0005, ADR 0006): the devsite server that stays on, one per machine. Caddy proxies every `*.internal` and `*.localhost` request here, and the node sends it to the project's dev server, relays it to the machine where the name is live, or answers the offline page; clients register projects through its API on the same port.
import DevsiteForwarding
import DevsiteMachine
import DevsiteMainMachine
import DevsiteNodeApi
import DevsitePeers
import DevsiteProjects
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// The node's exit code after an update: not 0, so the agent's `KeepAlive` starts the new node.
private let updatedExitCode: Int32 = 75

/// Why the node could not start.
package enum NodeError: Error {
    /// Another program listens on the port.
    case portTaken(Int)
}

/// DevsiteProjects keeps the ports in the state file, beside the projects.
extension Projects: SavedPeerPorts {
    package var peerPorts: [String: Int] {
        savedPorts.peers
    }

    package var fallbackPort: Int? {
        savedPorts.fallback
    }

    package func changePeerPorts(_ change: @escaping @Sendable (inout [String: Int]) -> Void) async throws {
        try await savePorts { change(&$0.peers) }.get()
    }

    package func saveFallbackPort(_ port: Int) async throws {
        try await savePorts { $0.fallback = port }.get()
    }
}

/// What a node takes from outside itself: from this Mac in devsite.app, from memory in a test.
package struct NodeSources: Sendable {
    let tailscale: any Tailscale
    let mainMachine: MainMachineSources
    let sleep: any SleepEvents
    let clock: any NodeClock

    package init(
        tailscale: any Tailscale, mainMachine: MainMachineSources, sleep: any SleepEvents, clock: any NodeClock,
    ) {
        self.tailscale = tailscale
        self.mainMachine = mainMachine
        self.sleep = sleep
        self.clock = clock
    }

    package static func thisMac(_ env: [String: String]) -> Self {
        Self(
            tailscale: MacTailscale(env: env), mainMachine: .thisMac(env),
            // The node needs about half a second to tell the other nodes.
            sleep: MacSleepEvents(holdSeconds: 10), clock: MacClock(),
        )
    }
}

/// One node: `init` builds its parts, each from the ones before it, `start` starts them in order, and `startEvents` then starts what hears this Mac.
package final class Node: Sendable {
    /// The port on 127.0.0.1, the one the OS gave when the node asked for 0.
    package let port: Int
    let projects: Projects
    let forwarder: Forwarder
    let tailnet: TailnetReader
    let names: LiveNames
    private let env: [String: String]
    private let clock: any NodeClock
    private let loopback: LoopbackPort
    /// A page's burst parses and writes on every core (#273).
    private let pageLoops = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
    /// The loop of the projects' state and of the count of each dev server's connections, which carries no browser connection (#278).
    private let projectsLoops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    /// The loops of the calls between nodes, both ways. On the loops that carry a page's burst, a question waited in the accept queue for over a second (#271).
    private let peerLoops = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
    let mainMachine: MainMachine
    private let listeners: PeerListeners
    private let api: Api
    private let end: NodeEnd
    private let updater: (any NodeUpdater)?
    private let brewUpgrades = BrewUpgradeWatch()
    private let browserListener = NIOLockedValueBox<(any Channel)?>(nil)
    private let refreshes = NIOLockedValueBox<Task<Void, Never>?>(nil)
    private let signalSources = NIOLockedValueBox<[any DispatchSourceSignal]>([])

    /// Takes the port on 127.0.0.1 (0 takes one the OS gives) and reads the state file. Every machine's node listens for the other nodes at one port, the loopback port; peerPort differs from it only in tests.
    init(
        port asked: Int, peerPort: Int?, env: [String: String], sources: NodeSources, makeUpdater: MakeUpdater?,
    ) throws {
        self.env = env
        clock = sources.clock
        loopback = try LoopbackPort(asked)
        port = loopback.port
        forwarder = Forwarder(loop: projectsLoops.next(), env: env)
        projects = Projects(loop: projectsLoops.next(), env: env, forwarder: forwarder)
        tailnet = TailnetReader(tailscale: sources.tailscale, clock: clock)
        let caller = PeerCaller(
            loops: peerLoops, peerPort: peerPort ?? port, saved: projects, tailscale: sources.tailscale, clock: clock,
        )
        names = LiveNames(projects: projects, tailnet: tailnet, caller: caller, clock: clock)
        mainMachine = MainMachine(sources: sources.mainMachine, tailnet: tailnet, caller: caller, clock: clock)
        let peerApi = PeerApi(
            env: env, projects: projects, tailscale: sources.tailscale, tailnet: tailnet, caller: caller,
            mainMachine: mainMachine, forwarder: forwarder,
        )
        listeners = PeerListeners(
            env: env, loops: peerLoops, caller: caller, tailscale: sources.tailscale, saved: projects,
        ) {
            PeerHandler(api: peerApi)
        }
        let ending = NodeEnd(
            projects: projects, mainMachine: mainMachine, sleep: sources.sleep,
        )
        end = ending
        // Sparkle relaunches nothing after an install (ADR 0008).
        updater = makeUpdater?({ writeUpdateMarker(env) }, { ending.exit(updatedExitCode) })
        var checkForUpdate: (@Sendable () -> Void)?
        if let found = updater {
            checkForUpdate = { Task { @MainActor in found.checkNow() } }
        }
        api = Api(
            ownPort: port, env: env, projects: projects, names: names, tailnet: tailnet, caller: caller,
            listeners: listeners, mainMachine: mainMachine,
            checkForUpdate: checkForUpdate,
        )
    }

    /// Answers requests on 127.0.0.1 from now on.
    @discardableResult
    func listen() throws -> Channel {
        let channel = try ServerBootstrap(group: pageLoops)
            .childChannelInitializer { [names, forwarder, api] channel in
                channel.eventLoop.makeCompletedFuture {
                    let ops = channel.pipeline.syncOperations
                    try ops.addHandler(HTTPResponseEncoder(), name: "encoder")
                    try ops.addHandler(
                        ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), name: "decoder",
                    )
                    // A request that does not parse gets a 400, as from the TypeScript node.
                    try ops.addHandler(HTTPServerProtocolErrorHandler(), name: "errors")
                    try ops.addHandler(RequestHandler(names: names, forwarder: forwarder, api: api), name: "requests")
                }
            }
            .withBoundSocket(loopback.socket).wait()
        browserListener.withLockedValue { $0 = channel }
        return channel
    }

    /// Reads the tailnet again, listens on this machine's Tailscale IPs, and tells the other machines the port.
    private func refresh() async {
        let net = await tailnet.refresh()
        await listeners.listen(on: net?.ips ?? [])
        // After the listen, so another node's vote reaches this one.
        await mainMachine.tick()
        if let net {
            await listeners.tellPort(to: net)
        }
    }

    func start() async throws {
        // Read before the first request: with no list of the other machines, a name live on one of them would get the offline page.
        await tailnet.refresh()
        await projects.saved()
        try listen()
        await refresh()
        await mainMachine.start()
        let every = env.devsite.tailnetRefresh ?? Double(tailnetRefreshMilliseconds) / 1000
        let refreshing = Task {
            await clock.every(every) { await self.refresh() }
        }
        refreshes.withLockedValue { $0 = refreshing }
    }

    /// Hears this Mac's sleep, which macOS posts on the main thread's run loop, watches Homebrew's upgrades, and starts the updater.
    @MainActor
    func startEvents() {
        end.sleep.start(
            sleep: { [mainMachine] in await mainMachine.sleep() }, wake: { [mainMachine] in await mainMachine.wake() },
        )
        brewUpgrades.start(env: env)
        updater?.start()
    }

    // Ends the node and leaves the process: it tells the nodes that follow it that it is going, then closes its ports and its connections. Only the tests call it, which run several nodes in one process, and the analyzer reads no test.
    // swiftlint:disable:next unused_declaration
    func stop() async {
        refreshes.withLockedValue { $0?.cancel() }
        brewUpgrades.stop()
        await end.finish()
        try? await browserListener.withLockedValue { $0 }?.close()
        listeners.stop()
        for loops in [pageLoops, peerLoops, projectsLoops] {
            try? await loops.shutdownGracefully()
        }
    }

    /// Runs the main thread's run loop, where macOS posts sleep and wake, until SIGTERM or SIGINT: the node then tells the nodes that follow it that it is going, and the process ends.
    package func run() -> Never {
        for signal in [SIGTERM, SIGINT] {
            Foundation.signal(signal, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signal, queue: .global())
            source.setEventHandler { self.end.exit(0) }
            source.resume()
            signalSources.withLockedValue { $0.append(source) }
        }
        // A port keeps the run loop running when no other source is on it.
        RunLoop.main.add(Port(), forMode: .default)
        while true {
            RunLoop.main.run()
        }
    }
}

@preconcurrency @MainActor
package func startNode(
    port: Int, peerPort: Int?, env: [String: String], makeUpdater: MakeUpdater?,
) throws -> Node {
    let node = try Node(
        port: port, peerPort: peerPort, env: env, sources: .thisMac(env), makeUpdater: makeUpdater,
    )
    try blocking { try await node.start() }
    node.startEvents()
    return node
}

/// The end of a node, and of its process.
private final class NodeEnd: Sendable {
    let sleep: any SleepEvents
    private let projects: Projects
    private let mainMachine: MainMachine
    private let started = NIOLockedValueBox(false)

    init(projects: Projects, mainMachine: MainMachine, sleep: any SleepEvents) {
        self.projects = projects
        self.mainMachine = mainMachine
        self.sleep = sleep
    }

    /// Tells the nodes that follow this one that it is going, and waits for the state file.
    func finish() async {
        sleep.stop()
        async let told: Void = mainMachine.close()
        async let saved: Void = projects.saved()
        _ = await (told, saved)
    }

    /// Finishes, and ends the process with the code. A second call while the node stops does nothing.
    func exit(_ code: Int32) {
        guard started.withLockedValue({ let first = !$0
            $0 = true
            return first
        }) else { return }
        let done = DispatchSemaphore(value: 0)
        Task {
            await finish()
            done.signal()
        }
        // A going that hangs does not keep the process.
        _ = done.wait(timeout: .now() + 2)
        Foundation.exit(code)
    }
}

/// Waits on async work from a caller that is no task, as the start is.
private func blocking(_ work: @escaping @Sendable () async throws -> Void) throws {
    let done = DispatchSemaphore(value: 0)
    let failure = NIOLockedValueBox<(any Error)?>(nil)
    Task.detached {
        do {
            try await work()
        } catch {
            failure.withLockedValue { $0 = error }
        }
        done.signal()
    }
    done.wait()
    if let error = failure.withLockedValue({ $0 }) {
        throw error
    }
}
