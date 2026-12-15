// The connection a node that follows the main machine keeps open to the main machine's node, which carries a heartbeat each interval (#110).
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// What the connection to the main machine's node reports, in order.
enum FollowEvent: Sendable {
    case connected(Channel)
    case connectFailed(timedOut: Bool)
    case head(status: UInt, protocolValue: String?)
    case heartbeat
    case going
    case closed
}

/// The connection to the main machine's node, while this node follows it.
final class Follow {
    let peer: Peer
    let route: [String]
    var lastHeartbeat = Date()
    /// The open connection that carries heartbeats.
    var conn: Channel?
    /// A connection that opens and has no answer yet.
    var pending: Channel?
    var connecting = false
    /// A check of whether the main machine is gone runs.
    var checking = false
    /// The log says the main machine is up and its node out of reach.
    var blockedLogged = false

    init(peer: Peer, route: [String]) {
        self.peer = peer
        self.route = route
    }
}

/// Reads the heartbeat lines of the main machine's answer.
final class HeartbeatReader: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    let events: AsyncStream<FollowEvent>.Continuation
    private var text = ""

    init(events: AsyncStream<FollowEvent>.Continuation) {
        self.events = events
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            events.yield(.head(status: head.status.code, protocolValue: head.headers.first(name: protocolHeader)))
        case let .body(chunk):
            text += String(buffer: chunk)
            while let newline = text.firstIndex(of: "\n") {
                let line = String(text[...newline])
                text = String(text[text.index(after: newline)...])
                if line == heartbeatLine {
                    events.yield(.heartbeat)
                }
                if line == goingLine {
                    events.yield(.going)
                }
            }
        case .end:
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        events.yield(.closed)
        events.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }
}

extension MainMachine {
    /// After missed heartbeats: a node that is stopped, hung, or on a machine that is gone loses the route. A main machine that is up but out of this node's reach keeps it (#126): two machines that cannot reach each other would otherwise take the route from each other in turn.
    func takeOverIfGone() async {
        guard let checked = follow, !checked.checking else { return }
        checked.checking = true
        let (answer, silence) = await reachPeer(checked.peer, "/hello", caller: caller, env: env)
        checked.checking = false
        guard follow === checked else { return }
        if case .refused = answer {
            return takeOver("missed \(Int(missedHeartbeats)) heartbeats")
        }
        if silence == .hung || silence == .gone {
            return takeOver("missed \(Int(missedHeartbeats)) heartbeats")
        }
        if silence == .blocked, !checked.blockedLogged {
            logError("\(checked.peer.machine) is up, but its node gives no answer: the split DNS route stays with it")
        }
        checked.blockedLogged = silence == .blocked
        // The connection may be one the network dropped with no word, so a new one replaces it.
        checked.conn?.close(promise: nil)
        checked.conn = nil
        checked.lastHeartbeat = Date()
        connect()
    }

    /// Another program, or nothing, at the port: the main machine's node may listen on a fallback port, which the next connect then takes.
    func relearnMainMachinePort() {
        guard let peer = follow?.peer else { return }
        let caller = caller
        Task { _ = await caller.ask(peer, "/hello") }
    }

    func connect() {
        guard let followed = follow, followed.conn == nil, !followed.connecting else { return }
        followed.connecting = true
        let (events, sink) = AsyncStream.makeStream(of: FollowEvent.self)
        Task {
            for await event in events {
                self.on(event, followed)
            }
        }
        let limit = TimeAmount.milliseconds(Int64(heartbeat * 1000))
        let peer = followed.peer
        let port = caller.portOf(peer)
        guard let address = try? SocketAddress(ipAddress: peer.ip, port: port) else {
            sink.yield(.connectFailed(timedOut: false))
            return sink.finish()
        }
        let opened = ClientBootstrap(group: caller.loop)
            .connectTimeout(limit)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(HeartbeatReader(events: sink))
                }
            }
            .connect(to: address)
        opened.whenFailure { error in
            if case ChannelError.connectTimeout = error {
                sink.yield(.connectFailed(timedOut: true))
            } else {
                sink.yield(.connectFailed(timedOut: false))
            }
            sink.finish()
        }
        opened.whenSuccess { channel in
            sink.yield(.connected(channel))
            var headers = HTTPHeaders()
            headers.add(name: "host", value: addressOf(peer.ip, port))
            headers.add(name: protocolHeader, value: String(peerProtocol))
            let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/heartbeats", headers: headers)
            channel.write(HTTPClientRequestPart.head(head), promise: nil)
            channel.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
        }
    }

    func on(_ event: FollowEvent, _ followed: Follow) {
        switch event {
        case let .connected(channel):
            followed.pending = channel
            if follow !== followed {
                channel.close(promise: nil)
                return
            }
            // No answer in one interval: the next interval tries again, and missed heartbeats start the takeover.
            let wait = heartbeat
            Task {
                try? await Task.sleep(for: .seconds(wait))
                self.noAnswer(followed, channel)
            }
        case let .connectFailed(timedOut):
            followed.connecting = false
            if !timedOut, follow === followed {
                relearnMainMachinePort()
            }
        case let .head(status, protocolValue):
            onHead(status: status, protocolValue: protocolValue, followed)
        case .heartbeat:
            followed.lastHeartbeat = Date()
            followed.blockedLogged = false
        case .going:
            if follow === followed {
                takeOver("is going")
            }
        case .closed:
            onClosed(followed)
        }
    }

    private func onHead(status: UInt, protocolValue: String?, _ followed: Follow) {
        followed.connecting = false
        guard let channel = followed.pending else { return }
        followed.pending = nil
        guard follow === followed else { return channel.close(promise: nil) }
        // A node that answers but sends no heartbeats (another protocol, an older devsite) does not count as gone; a program that is no node does.
        guard protocolValue == String(peerProtocol), status == 200 else {
            if protocolValue != nil {
                followed.lastHeartbeat = Date()
            } else {
                relearnMainMachinePort()
            }
            return channel.close(promise: nil)
        }
        followed.conn = channel
    }

    private func onClosed(_ followed: Follow) {
        if let pending = followed.pending {
            // Closed before an answer, as from a program that is no node: the port is looked for again.
            followed.pending = nil
            followed.connecting = false
            pending.close(promise: nil)
            if follow === followed {
                relearnMainMachinePort()
            }
        }
        followed.conn = nil
    }

    func noAnswer(_ followed: Follow, _ channel: Channel) {
        guard followed.pending === channel else { return }
        followed.pending = nil
        followed.connecting = false
        channel.close(promise: nil)
    }

    /// Each answer ends with `going`, so its connection leaves the followers and gets no heartbeat after its end.
    func sendGoing() async {
        let channels = Array(followers.values)
        followers = [:]
        await withTaskGroup(of: Void.self) { group in
            for channel in channels {
                group.addTask {
                    let written = channel.eventLoop.makePromise(of: Void.self)
                    let once = NIOLockedValueBox(false)
                    let finish: @Sendable () -> Void = {
                        if once.withLockedValue({ let first = !$0
                            $0 = true
                            return first
                        }) {
                            written.succeed()
                        }
                    }
                    channel.eventLoop.scheduleTask(in: .milliseconds(500)) { finish() }
                    channel.write(
                        HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(string: goingLine))), promise: nil,
                    )
                    channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in finish() }
                    try? await written.futureResult.get()
                }
            }
        }
    }
}
