// The node (ADR 0005, ADR 0006): the devsite server that stays on, one per machine. Caddy proxies every `*.internal` and `*.localhost` request here, and the node sends it to the project's dev server, relays it to the machine where the name is live, or answers the offline page; clients register projects through its API on the same port.
import DevsiteForwarding
import DevsiteMachine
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

/// One node: `init` builds its parts, each from the ones before it, and `start` starts them in order.
package final class Node: Sendable {
    /// The port on 127.0.0.1, the one the OS gave when the node asked for 0.
    package let port: Int
    let projects: Projects
    let forwarder: Forwarder
    let tailnet: TailnetReader
    let names: LiveNames
    private let env: [String: String]
    private let loopback: LoopbackPort
    /// A page's burst parses and writes on every core (#273).
    private let pageLoops = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
    /// The loop of the projects' state and of the count of each dev server's connections, which carries no browser connection (#278).
    private let projectsLoops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    /// The loops of the calls between nodes, both ways. On the loops that carry a page's burst, a question waited in the accept queue for over a second (#271).
    private let peerLoops = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
    private let mainMachine: MainMachine
    private let listeners: PeerListeners
    private let api: Api
    private let end: NodeEnd
    private let updater: (any NodeUpdater)?
    private let brewUpgrades = BrewUpgradeWatch()
    private let signalSources = NIOLockedValueBox<[any DispatchSourceSignal]>([])

    /// Takes the port on 127.0.0.1 (0 takes one the OS gives) and reads the state file. Every machine's node listens for the other nodes at one port, the loopback port; peerPort differs from it only in tests.
    init(port asked: Int, peerPort: Int?, env: [String: String], makeUpdater: MakeUpdater?) throws {
        self.env = env
        loopback = try LoopbackPort(asked)
        port = loopback.port
        forwarder = Forwarder(loop: projectsLoops.next(), env: env)
        projects = Projects(loop: projectsLoops.next(), env: env, forwarder: forwarder)
        tailnet = TailnetReader(env: env)
        let caller = PeerCaller(loops: peerLoops, peerPort: peerPort ?? port, saved: projects)
        names = LiveNames(projects: projects, tailnet: tailnet, caller: caller)
        mainMachine = MainMachine(env: env, tailnet: tailnet, caller: caller)
        let peerApi = PeerApi(
            env: env, projects: projects, tailnet: tailnet, caller: caller, mainMachine: mainMachine,
            forwarder: forwarder,
        )
        listeners = PeerListeners(env: env, loops: peerLoops, caller: caller, saved: projects) {
            PeerHandler(api: peerApi)
        }
        let ending = NodeEnd(
            projects: projects, mainMachine: mainMachine, sleep: SleepListener(env: env, mainMachine: mainMachine),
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
    func listen() throws -> Channel {
        try ServerBootstrap(group: pageLoops)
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

    @MainActor
    fileprivate func start() throws {
        // Read before the first request: with no list of the other machines, a name live on one of them would get the offline page.
        blocking { await self.tailnet.refresh() }
        blocking { await self.projects.saved() }
        _ = try listen()
        blocking { await self.refresh() }
        blocking { await self.mainMachine.start() }
        let every = env.devsite.tailnetRefresh ?? Double(tailnetRefreshMilliseconds) / 1000
        // Detached, so the refresh runs off the main thread, which the start runs on for the updater.
        Task.detached {
            while true {
                try? await Task.sleep(for: .seconds(every))
                await self.refresh()
            }
        }
        end.sleep.start()
        brewUpgrades.start(env: env)
        updater?.start()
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
    let node = try Node(port: port, peerPort: peerPort, env: env, makeUpdater: makeUpdater)
    try node.start()
    return node
}

/// The end of the node's process.
private final class NodeEnd: Sendable {
    let sleep: SleepListener
    private let projects: Projects
    private let mainMachine: MainMachine
    private let started = NIOLockedValueBox(false)

    init(projects: Projects, mainMachine: MainMachine, sleep: SleepListener) {
        self.projects = projects
        self.mainMachine = mainMachine
        self.sleep = sleep
    }

    /// Tells the nodes that follow this one that it is going, and ends the process with the code. A second call while the node stops does nothing.
    func exit(_ code: Int32) {
        guard started.withLockedValue({ let first = !$0
            $0 = true
            return first
        }) else { return }
        sleep.stop()
        let done = DispatchSemaphore(value: 0)
        Task {
            async let told: Void = mainMachine.close()
            async let saved: Void = projects.saved()
            _ = await (told, saved)
            done.signal()
        }
        // A going that hangs does not keep the process.
        _ = done.wait(timeout: .now() + 2)
        Foundation.exit(code)
    }
}

/// Waits on async work from a caller that is no task, as the start is.
private func blocking(_ work: @escaping @Sendable () async -> Void) {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        await work()
        done.signal()
    }
    done.wait()
}
