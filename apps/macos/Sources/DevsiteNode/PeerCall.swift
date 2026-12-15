// A call from this node to another machine's node, and the ports it tries.
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// denied: a node on this protocol refused the call (its whois named another user). refused: the machine is reachable and nothing listens on the port (no devsite, or its node stopped). timeout: no reply (the machine sleeps, is off, or its firewall drops the call). notANode: another program on the port: an HTTP answer with no protocol header (http), one that is no HTTP, or a connection it closes.
enum PeerAnswer: Sendable {
    case answer(Data)
    case otherProtocol(Int?)
    case notANode(http: Bool)
    case refused
    case timeout
    case denied

    /// Nothing, or another program, at the port: the machine's node may listen on a fallback port. A timeout is not one: the machine sleeps or drops the call, and its fallback ports would wait as long.
    var nodeMayBeElsewhere: Bool {
        switch self {
        case .refused, .notANode: true
        default: false
        }
    }

    /// A node answered: on this protocol or another, or with a refusal of its own.
    var fromNode: Bool {
        switch self {
        case .answer, .otherProtocol, .denied: true
        default: false
        }
    }

    /// nil with no answer, or with one of another shape.
    func read<Answer: Decodable>(_: Answer.Type) -> Answer? {
        guard case let .answer(data) = self else { return nil }
        return try? JSONDecoder().decode(Answer.self, from: data)
    }
}

enum CallError: Error {
    case timeout
    case closed
}

/// A whole HTTP answer, read before the call ends. The answer, a close, an error, the time limit, and a failed connect each complete the call's promise; NIO keeps the first and ignores the rest. On the channel's loop.
private final class Collector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    /// The call in flight; nil while the connection waits idle for the next.
    var promise: EventLoopPromise<(HTTPResponseHead, ByteBuffer)>?
    private var head: HTTPResponseHead?
    private var body: ByteBuffer?

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            self.head = head
            body = context.channel.allocator.buffer(capacity: 0)
        case var .body(chunk):
            if (body?.readableBytes ?? 0) + chunk.readableBytes <= maxBody {
                body?.writeBuffer(&chunk)
            }
        case .end:
            if let head, let body {
                promise?.succeed((head, body))
            }
            promise = nil
            head = nil
            body = nil
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        promise?.fail(CallError.closed)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        promise?.fail(error)
        context.close(promise: nil)
    }
}

/// A connection to another node that answered and kept it open, for the next call to the same address: a question over the tailnet then costs no new connect, which a lost SYN delays by a second (#271).
private struct IdleCall {
    let channel: Channel
    let collector: Collector
}

/// The most idle connections kept to one address: a node asks one name at a time, and the takeover vote asks each machine once.
private let idlePerAddress = 4

private let idleCalls = NIOLockedValueBox<[String: [IdleCall]]>([:])

/// One HTTP request to another node, with a limit on the whole call, on a connection an earlier call left open, or on a new one. A kept connection the other node closed meanwhile fails at once, and the call goes again on a new connection.
func httpCall(
    on loop: EventLoop, to address: SocketAddress, head: HTTPRequestHead, body: Data?, seconds: Double,
) async -> Result<(HTTPResponseHead, ByteBuffer), Error> {
    let key = "\(address)"
    while let idle = idleCalls.withLockedValue({ $0[key]?.popLast() }) {
        guard idle.channel.isActive else { continue }
        let result = await send(head, body: body, on: idle, address: address, seconds: seconds)
        if case let .failure(error) = result, error as? CallError == .closed || error is IOError {
            continue
        }
        return result
    }
    let collector = Collector()
    let connected = ClientBootstrap(group: loop)
        .connectTimeout(.milliseconds(Int64(seconds * 1000)))
        .channelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHTTPClientHandlers()
                try channel.pipeline.syncOperations.addHandler(collector)
            }
        }
        .connect(to: address)
    do {
        let channel = try await connected.get()
        return await send(head, body: body, on: IdleCall(channel: channel, collector: collector), address: address,
                          seconds: seconds)
    } catch {
        return .failure(error)
    }
}

private func send(
    _ head: HTTPRequestHead, body: Data?, on call: IdleCall, address: SocketAddress, seconds: Double,
) async -> Result<(HTTPResponseHead, ByteBuffer), Error> {
    let channel = call.channel
    let promise = channel.eventLoop.makePromise(of: (HTTPResponseHead, ByteBuffer).self)
    let limit = channel.eventLoop.scheduleTask(in: .milliseconds(Int64(seconds * 1000))) {
        promise.fail(CallError.timeout)
    }
    channel.eventLoop.execute {
        guard channel.isActive else { return promise.fail(CallError.closed) }
        call.collector.promise = promise
        var sent = head
        sent.headers.replaceOrAdd(name: "host", value: addressOf(address.ipAddress ?? "", address.port ?? 0))
        if let body {
            sent.headers.replaceOrAdd(name: "content-length", value: String(body.count))
        }
        channel.write(HTTPClientRequestPart.head(sent), promise: nil)
        if let body {
            channel.write(HTTPClientRequestPart.body(.byteBuffer(ByteBuffer(bytes: body))), promise: nil)
        }
        channel.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
    }
    defer { limit.cancel() }
    do {
        let answer = try await promise.futureResult.get()
        keepOrClose(call, key: "\(address)", reusable: answer.0.isKeepAlive)
        return .success(answer)
    } catch {
        channel.close(promise: nil)
        return .failure(error)
    }
}

private func keepOrClose(_ call: IdleCall, key: String, reusable: Bool) {
    let kept = reusable && idleCalls.withLockedValue { calls in
        guard (calls[key]?.count ?? 0) < idlePerAddress else { return false }
        calls[key, default: []].append(call)
        return true
    }
    if !kept {
        call.channel.close(promise: nil)
    }
}

/// The machine is out of reach, as a machine that sleeps or is off.
private let noRoute: Set<Int32> = [EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ETIMEDOUT]

func askPeer(on loop: EventLoop, ip: String, port: Int, path: String, body: Data?) async -> PeerAnswer {
    guard let address = try? SocketAddress(ipAddress: ip, port: port) else { return .notANode(http: false) }
    let head = HTTPRequestHead(
        version: .http1_1, method: body == nil ? .GET : .POST, uri: path,
        headers: [protocolHeader: String(peerProtocol)],
    )
    let result = await httpCall(on: loop, to: address, head: head, body: body, seconds: peerSeconds)
    switch result {
    case let .success((head, body)):
        guard let theirs = head.headers.first(name: protocolHeader) else { return .notANode(http: true) }
        guard theirs == String(peerProtocol) else { return .otherProtocol(Int(theirs)) }
        guard (200 ..< 300).contains(head.status.code) else { return .denied }
        let data = Data(body.readableBytesView)
        // An answer that is no JSON comes from no node.
        guard (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil else {
            return .notANode(http: false)
        }
        return .answer(data)
    case let .failure(error):
        return peerAnswer(of: error)
    }
}

/// What a call that got no answer says about the peer.
private func peerAnswer(of error: Error) -> PeerAnswer {
    if let ioError = error as? IOError {
        if ioError.errnoCode == ECONNREFUSED {
            return .refused
        }
        return noRoute.contains(ioError.errnoCode) ? .timeout : .notANode(http: false)
    }
    if error as? CallError == .timeout {
        return .timeout
    }
    if case ChannelError.connectTimeout = error {
        return .timeout
    }
    return .notANode(http: false)
}

/// Peer IP → the port its node told this one. The loop's state.json keeps them; a call reads them from any thread.
typealias PeerPorts = NIOLockedValueBox<[String: Int]>

/// Calls to the other nodes: at the port the peer's node told, then at the peer port; after a refusal or another program's answer there, at the fallback ports, all at once.
final class PeerCaller: Sendable {
    /// Another one for each call, so a slow machine's calls never hold up the others'.
    var loop: EventLoop {
        peerGroup.next()
    }

    let ports: PeerPorts
    /// Called on any thread after a change to `ports`, so the state file keeps it.
    let save: @Sendable () -> Void
    /// Peer IP → the fallback port its node answered on.
    private let found = NIOLockedValueBox<[String: Int]>([:])
    private let peerPort = NIOLockedValueBox(0)

    init(ports: PeerPorts, save: @escaping @Sendable () -> Void) {
        self.ports = ports
        self.save = save
    }

    /// The port every node listens on for the others; known once the loopback listener is bound.
    var peersAt: Int {
        get { peerPort.withLockedValue { $0 } }
        set { peerPort.withLockedValue { $0 = newValue } }
    }

    func ask(_ peer: Peer, _ path: String) async -> PeerAnswer {
        await ask(peer, path, body: nil)
    }

    func ask(_ peer: Peer, _ path: String, body: Data?) async -> PeerAnswer {
        if let saved = ports.withLockedValue({ $0[peer.ip] }) {
            let answer = await askPeer(on: loop, ip: peer.ip, port: saved, path: path, body: body)
            if !answer.nodeMayBeElsewhere {
                return answer
            }
            // The node may have told another port during the call.
            let deleted = ports.withLockedValue { ports in
                guard ports[peer.ip] == saved else { return false }
                ports[peer.ip] = nil
                return true
            }
            if deleted {
                save()
            }
        }
        if let known = found.withLockedValue({ $0[peer.ip] }) {
            let answer = await askPeer(on: loop, ip: peer.ip, port: known, path: path, body: body)
            if !answer.nodeMayBeElsewhere {
                return answer
            }
            found.withLockedValue { $0[peer.ip] = nil }
        }
        let first = await askPeer(on: loop, ip: peer.ip, port: peersAt, path: path, body: body)
        if !first.nodeMayBeElsewhere {
            return first
        }
        let tries = await withTaskGroup(of: (Int, PeerAnswer).self) { group in
            for port in fallbackPorts(peersAt) {
                group.addTask { await (port, askPeer(on: self.loop, ip: peer.ip, port: port, path: path, body: body)) }
            }
            return await group.reduce(into: []) { $0.append($1) }.sorted { $0.0 < $1.0 }
        }
        guard let hit = tries.first(where: { $0.1.fromNode }) else { return first }
        found.withLockedValue { $0[peer.ip] = hit.0 }
        return hit.1
    }

    /// The port the peer's node told, else the fallback port it last answered on, else the peer port.
    func portOf(_ peer: Peer) -> Int {
        ports.withLockedValue { $0[peer.ip] } ?? found.withLockedValue { $0[peer.ip] } ?? peersAt
    }
}

/// A hung node's machine still accepts the connection, while a Tailscale access rule drops it.
func connects(on loop: EventLoop, ip: String, port: Int, seconds: Double) async -> Bool {
    guard let address = try? SocketAddress(ipAddress: ip, port: port) else { return false }
    let channel = try? await ClientBootstrap(group: loop)
        .connectTimeout(.milliseconds(Int64(seconds * 1000)))
        .connect(to: address).get()
    try? await channel?.close()
    return channel != nil
}

/// Why a node gave no answer (#126). blocked: its machine is up, but no call reaches the node (a firewall or a Tailscale access rule). hung: its machine accepts the connection, and the node sends nothing. gone: its machine sleeps, is off, or left the network.
enum Silence {
    case blocked
    case hung
    case gone
}

/// A call to a peer's node, with the ping and the connection that tell why it gave no answer, at once, so a machine that sleeps costs one wait.
func reachPeer(
    _ peer: Peer, _ path: String, caller: PeerCaller, env: [String: String],
) async -> (answer: PeerAnswer, silence: Silence?) {
    async let answer = caller.ask(peer, path)
    async let opened = connects(on: caller.loop, ip: peer.ip, port: caller.portOf(peer), seconds: peerSeconds)
    async let pong = pongs(peer.ip, env: env)
    let (got, open, isUp) = await (answer, opened, pong)
    switch got {
    case .timeout:
        return (got, open ? .hung : isUp ? .blocked : .gone)
    case .notANode:
        return (got, isUp ? .blocked : .gone)
    default:
        return (got, nil)
    }
}
