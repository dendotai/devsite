// The other machines' nodes (#66): the listeners on this machine's Tailscale IPs, the routes other nodes call there, and the asks this node sends them.
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// What a node tells another node about one of its projects; folder, and the folder in startLine, start with `~` for a path in its home. project, lastUsed and startLine are absent from an older node.
struct PeerProject: Codable, Sendable {
    let folder: String
    let live: Bool
    let project: String?
    let lastUsed: String?
    let startLine: String?

    init(folder: String, live: Bool, project: String?, lastUsed: String?, startLine: String?) {
        self.folder = folder
        self.live = live
        self.project = project
        self.lastUsed = lastUsed
        self.startLine = startLine
    }

    init?(json: [String: Any]?) {
        guard let sent = json?["project"] as? [String: Any], let sentFolder = sent["folder"] as? String,
              let sentLive = sent["live"] as? NSNumber, CFGetTypeID(sentLive) == CFBooleanGetTypeID()
        else { return nil }
        self.init(
            folder: sentFolder, live: sentLive.boolValue, project: sent["project"] as? String,
            lastUsed: sent["lastUsed"] as? String,
            startLine: sent["startLine"] as? String,
        )
    }
}

struct PeerRecord: Sendable {
    let peer: Peer
    let project: PeerProject
}

/// One per Tailscale IP of this machine: the address the node listens on for other machines, with the error code while another program holds the port, and the fallback address it listens on meanwhile.
struct TailnetListener: Encodable {
    let address: String
    let error: String?
    let fallback: String?
}

/// The loops of the calls between nodes, both ways, for as long as the process runs. On the loops that carry a page's burst, a question waited in the accept queue for over a second (#271).
let peerGroup = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)

/// A listener for the other nodes on one Tailscale IP, and the connections it took, which a stop closes too.
final class PeerListener: Sendable {
    let channel: Channel
    let port: Int
    let children: NIOLockedValueBox<[ObjectIdentifier: Channel]>

    init(channel: Channel, port: Int, children: NIOLockedValueBox<[ObjectIdentifier: Channel]>) {
        self.channel = channel
        self.port = port
        self.children = children
    }

    func stop() {
        channel.close(promise: nil)
        for child in children.withLockedValue({ Array($0.values) }) {
            child.close(promise: nil)
        }
    }
}

/// A live name found on another machine is kept this long, so a page's many requests do not each ask every machine; a name live on no machine is asked again at the next request, so a dev server started on any machine opens at once.
private let livePeerSeconds = 5.0

private func errorCode(_ error: Error) -> String {
    switch (error as? IOError)?.errnoCode {
    case EADDRINUSE: "EADDRINUSE"
    case EADDRNOTAVAIL: "EADDRNOTAVAIL"
    case EACCES: "EACCES"
    case EPERM: "EPERM"
    case EINVAL: "EINVAL"
    default: "error"
    }
}

/// The machine where a name is live, if any, and each other machine's record of the name; why: for each other machine with no live record, why not, for the log line of an offline page.
struct LiveLookup {
    var live: Peer?
    var records: [PeerRecord] = []
    var why: [String] = []
}

/// What a question for a name found on the other machines, as `LiveLookup`, with the live machine's record.
struct LiveAnswers {
    var live: PeerRecord?
    var records: [PeerRecord] = []
    var why: [String] = []
}

extension PeerAnswer {
    /// Why a machine's answer holds no record of the name, after the machine's name in a log line.
    func missed(_ name: String) -> String {
        switch self {
        case .answer: "does not know \(name)"
        case .otherProtocol: "runs another version of devsite"
        case .notANode: "has no devsite node at its port"
        case .refused: "refused the call"
        case .timeout: "did not answer in time"
        case .denied: "refused this machine's call"
        }
    }
}

extension NodeCore {
    var tailnet: Tailnet? {
        tailnetBox.withLockedValue { $0 }
    }

    /// One machine's record of a name, or why it has none.
    private func ask(_ peer: Peer, for name: String) async -> (record: PeerRecord?, why: String?) {
        var answer = await caller.ask(peer, "/projects/\(name)")
        // A call refused or dropped at once, as in a page's burst, is asked once more, all its ports again; a machine that sleeps times out, and is not.
        switch answer {
        case .refused, .notANode(http: false):
            answer = await caller.ask(peer, "/projects/\(name)")
        default:
            break
        }
        guard let project = PeerProject(json: answer.json)
        else { return (nil, "\(peer.machine) \(answer.missed(name))") }
        let record = PeerRecord(peer: peer, project: project)
        return (record, project.live ? nil : "\(peer.machine) does not have \(name) live")
    }

    /// Each other machine's record of a name, until one says it is live: the relay needs no more, and a machine that sleeps costs no wait then.
    func askPeersUntilLive(_ name: String, _ peers: [Peer]) async -> LiveAnswers {
        guard !peers.isEmpty else { return LiveAnswers(why: ["this machine knows no other machine"]) }
        return await withCheckedContinuation { continuation in
            let tally = NIOLockedValueBox((left: peers.count, found: LiveAnswers(), done: false))
            for peer in peers {
                Task {
                    let (record, why) = await self.ask(peer, for: name)
                    let result: LiveAnswers? = tally.withLockedValue { tally in
                        if let record {
                            tally.found.records.append(record)
                        }
                        if let why {
                            tally.found.why.append(why)
                        }
                        tally.left -= 1
                        guard !tally.done else { return nil }
                        if let record, record.project.live {
                            tally.done = true
                            tally.found.live = record
                            return tally.found
                        }
                        guard tally.left == 0 else { return nil }
                        tally.done = true
                        return tally.found
                    }
                    if let result {
                        continuation.resume(returning: result)
                    }
                }
            }
        }
    }

    /// The machine a request for a name not live here goes to; the peer list is the last refresh's, as this runs for each request of a page. The requests of a page's burst share one question, as hundreds of calls at once fail (#267).
    func findLive(_ name: String) async -> LiveLookup {
        if let kept = livePeers.withLockedValue({ $0[name] }), kept.until > Date() {
            return LiveLookup(live: kept.peer)
        }
        let lookup = lookups.withLockedValue { lookups in
            if let asking = lookups[name] {
                return asking
            }
            let asking = Task { await self.askOnce(name) }
            lookups[name] = asking
            return asking
        }
        return await lookup.value
    }

    private func askOnce(_ name: String) async -> LiveLookup {
        let found = await askPeersUntilLive(name, tailnet?.peers ?? [])
        // The answer is kept before the question ends, so no request comes between to ask again.
        lookups.withLockedValue { lookups in
            if let live = found.live {
                keepLive(name, on: live.peer)
                loggedOffline.withLockedValue { _ = $0.remove(name) }
            }
            lookups[name] = nil
        }
        return LiveLookup(live: found.live?.peer, records: found.records, why: found.why)
    }

    /// A page that loads for longer than livePeerSeconds then asks no question in the middle of its burst, when that machine's node can be too busy to answer in time (#269).
    func keepLive(_ name: String, on peer: Peer) {
        livePeers.withLockedValue { $0[name] = (peer, Date().addingTimeInterval(livePeerSeconds)) }
    }

    func forgetLive(_ name: String) {
        livePeers.withLockedValue { $0[name] = nil }
    }

    /// The name alone decides, so two repos with one devSite name meet the same refusal as one repo on two machines.
    func liveElsewhere(_ name: String) async -> String? {
        guard let fresh = await readTailnet(env: env),
              let live = await askPeersUntilLive(name, fresh.peers).live else { return nil }
        return "\(name).internal runs on \(live.peer.machine) from \(live.project.folder)"
    }

    /// A port another machine's node listens on, by that machine's IP; that machine's peer port deletes the saved one. The answer completes once it is on disk. On the loop.
    func keepPeerPort(_ ip: String, _ port: Int) -> EventLoopFuture<Void> {
        let kept: Int? = port == caller.peersAt ? nil : port
        let changed = peerPorts.withLockedValue { ports in
            guard ports[ip] != kept else { return false }
            ports[ip] = kept
            return true
        }
        return changed ? save() : loop.makeSucceededVoidFuture()
    }

    // MARK: The listeners on the Tailscale IPs

    private func bindPeer(_ ip: String, _ port: Int) async throws -> PeerListener {
        let address = try SocketAddress(ipAddress: ip, port: port)
        let children = NIOLockedValueBox<[ObjectIdentifier: Channel]>([:])
        let channel = try await ServerBootstrap(group: peerGroup)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                children.withLockedValue { $0[ObjectIdentifier(channel)] = channel }
                channel.closeFuture.whenComplete { _ in
                    children.withLockedValue { $0[ObjectIdentifier(channel)] = nil }
                }
                return channel.eventLoop.makeCompletedFuture {
                    let ops = channel.pipeline.syncOperations
                    try ops.addHandler(HTTPResponseEncoder())
                    try ops.addHandler(ByteToMessageHandler(HTTPRequestDecoder()))
                    try ops.addHandler(HTTPServerProtocolErrorHandler())
                    try ops.addHandler(PeerHandler(core: self))
                }
            }
            .bind(to: address).get()
        return PeerListener(channel: channel, port: channel.localAddress?.port ?? port, children: children)
    }

    /// Reads the tailnet again and listens on each Tailscale IP of this machine, at the peer port, or at a fallback port while another program holds it; Tailscale can start after the node or give it a new IP.
    func refresh() async {
        let started = refreshing.withLockedValue { busy in
            guard !busy else { return false }
            busy = true
            return true
        }
        guard started else { return }
        defer { refreshing.withLockedValue { $0 = false } }
        let net = await readTailnet(env: env)
        tailnetBox.withLockedValue { $0 = net }
        let wanted = net?.ips ?? []
        let peersAt = caller.peersAt
        let gone = listeners.withLockedValue { held in
            failedIps.withLockedValue { $0 = $0.filter { wanted.contains($0.key) } }
            let gone = held.filter { !wanted.contains($0.key) }
            held = held.filter { wanted.contains($0.key) }
            return gone
        }
        for listener in gone.values {
            listener.stop()
        }
        for ip in wanted {
            let held = listeners.withLockedValue { $0[ip] }
            if held?.port == peersAt {
                continue
            }
            do {
                let listener = try await bindPeer(ip, peersAt)
                // The fallback port takes no new call; the heartbeat connections on it stay, so the nodes that follow this one miss no heartbeat.
                held?.channel.close(promise: nil)
                listeners.withLockedValue { $0[ip] = listener }
                failedIps.withLockedValue { $0[ip] = nil }
                continue
            } catch {
                let first = failedIps.withLockedValue { failed in
                    defer { failed[ip] = errorCode(error) }
                    return failed[ip] == nil
                }
                if first {
                    logError("cannot listen on \(addressOf(ip, peersAt)): \(error)")
                }
            }
            if held != nil {
                continue
            }
            await listenOnFallback(ip, peersAt)
        }
        // After the listen, so another node's vote reaches this one.
        await mainMachine.tick()
        await tellPortAtRefresh()
    }

    private func listenOnFallback(_ ip: String, _ peersAt: Int) async {
        let saved = try? await loop.submit { self.state.fallbackPort }.get()
        let fromOs = saved.map { [$0, 0] } ?? [0]
        for port in fallbackPorts(peersAt) + fromOs {
            guard let listener = try? await bindPeer(ip, port) else { continue }
            listeners.withLockedValue { $0[ip] = listener }
            let bound = listener.port
            if fromOs.contains(port) {
                try? await loop.flatSubmit {
                    guard self.state.fallbackPort != bound else { return self.loop.makeSucceededVoidFuture() }
                    self.state.fallbackPort = bound
                    return self.save()
                }.get()
            }
            logError("the other machines reach this node on \(addressOf(ip, bound))")
            return
        }
    }

    /// Every refresh while the node is away from the peer port, as a machine that was off or asleep missed the last one; once back, one call with the peer port, which no refresh waits on.
    private func tellPortAtRefresh() async {
        guard let ip = tailnet?.selfIp, let port = listeners.withLockedValue({ $0[ip]?.port }) else { return }
        let peersAt = caller.peersAt
        if port != peersAt {
            away.withLockedValue { $0 = true }
            await sendPort(port)
        } else if away.withLockedValue({ let was = $0
            $0 = false
            return was
        }) {
            Task { await self.sendPort(peersAt) }
        }
    }

    private func sendPort(_ port: Int) async {
        let peers = tailnet?.peers ?? []
        let body = Data(#"{"port":\#(port)}"#.utf8)
        let caller = caller
        await withTaskGroup(of: Void.self) { group in
            for peer in peers {
                group.addTask { _ = await caller.ask(peer, "/port", body: body) }
            }
        }
    }

    func tailnetListeners() -> [TailnetListener] {
        let peersAt = caller.peersAt
        return (tailnet?.ips ?? []).map { ip in
            let error = failedIps.withLockedValue { $0[ip] }
            let fallback = error == nil ? nil : listeners.withLockedValue { $0[ip]?.port }.map { addressOf(ip, $0) }
            return TailnetListener(address: addressOf(ip, peersAt), error: error, fallback: fallback)
        }
    }

    /// The macOS firewall closes every call to a program it blocks, from this machine too, except on loopback (#126). DEVSITE_SELF_AT (host:port) names the address to call in tests, where every node listens on loopback.
    func answersOnTailnet() async -> Bool? {
        let ip: String
        let port: Int
        if let selfAt = env["DEVSITE_SELF_AT"], let colon = selfAt.lastIndex(of: ":") {
            ip = String(selfAt[..<colon])
            port = Int(selfAt[selfAt.index(after: colon)...]) ?? 0
        } else {
            let failed = failedIps.withLockedValue { $0 }
            guard let found = tailnet?.ips.first(where: { failed[$0] == nil }) else { return nil }
            ip = found
            port = caller.peersAt
        }
        return await askPeer(on: caller.loop, ip: ip, port: port, path: "/hello", body: nil).fromNode
    }
}
