// The node's HTTP/1.1 connections to one dev server (#239), reused between requests, and capped under the dev server's listen queue (128 on macOS, #233).
import NIOCore
import NIOHTTP1
import NIOPosix

/// The most connections the node holds to one dev server at once, far under the listen queue. A request past it waits in the node for a free connection.
let maxDevServerConnections = 32
/// Under Vite's 5 s keep-alive, so the node closes an idle connection before the dev server does.
let devServerIdleTimeout = TimeAmount.seconds(2)
/// The dial_timeout of the Caddy route to the main machine.
let devServerConnectTimeout = TimeAmount.milliseconds(1500)

/// A request to a dev server: on a connection of its pool, which goes back there for the next request.
struct DevServerConnector: Connector {
    private let pool: DevServerPool
    private let ticket: PoolTicket
    let extraHeaders: HTTPHeaders = [:]

    init(pool: DevServerPool, loop: EventLoop) {
        self.pool = pool
        ticket = PoolTicket(loop: loop)
    }

    func open(for _: Exchange) -> EventLoopFuture<Channel> {
        pool.acquire(ticket, fresh: false)
    }

    /// The dev server may close a reused connection just as a request arrives.
    func openAgain() -> EventLoopFuture<Channel>? {
        ticket.reused ? pool.acquire(ticket, fresh: true) : nil
    }

    func settled(_: Exchange) {
        pool.cancel(ticket)
    }

    func release(_ connection: Channel) {
        pool.release(connection)
    }
}

/// One request's place in the pool: the connection it waits for, if any. Its fields change on the pool's loop; `reused` is set before the connection is handed over, so the request's own loop reads it after.
final class PoolTicket: @unchecked Sendable {
    /// The loop of the browser's connection: a new connection to the dev server opens there, so its answer is parsed on that core.
    let loop: EventLoop
    fileprivate var promise: EventLoopPromise<Channel>?
    /// A new connection only: the request goes again after the dev server dropped a reused one.
    fileprivate var fresh = false
    /// The connection last handed out carried an earlier request, so the dev server may close it as this one arrives.
    fileprivate(set) var reused = false

    init(loop: EventLoop) {
        self.loop = loop
    }
}

/// Its state lives on one loop, so the cap counts the connections of every loop; each call from another thread hops there first. A connection opens on the loop of the request that asked for it.
final class DevServerPool: @unchecked Sendable {
    private let port: Int
    private let loop: EventLoop
    private let idleTimeout: TimeAmount
    /// Connections that count against the cap: connecting, in use, and idle.
    private var open = 0
    private var idle: [(channel: Channel, timer: Scheduled<Void>)] = []
    /// Requests that wait for a connection, oldest first; the node tests read it.
    private(set) var waiting: [PoolTicket] = []
    /// The project left this port: a connection that comes back closes.
    private var retired = false

    init(port: Int, loop: EventLoop, idleTimeout: TimeAmount) {
        self.port = port
        self.loop = loop
        self.idleTimeout = idleTimeout
    }

    /// An idle connection, or a new one within the cap; past the cap, the ticket waits with no time limit. fresh: a new connection only, for a request sent again.
    func acquire(_ ticket: PoolTicket, fresh: Bool) -> EventLoopFuture<Channel> {
        let promise = loop.makePromise(of: Channel.self)
        // At once on the pool's loop, so a cancel from that loop never comes before it.
        onLoop {
            ticket.promise = promise
            ticket.fresh = fresh
            // A request on another loop can read its project just before the port is retired.
            guard !self.retired else { return self.fail(ticket, ChannelError.ioOnClosedChannel) }
            self.waiting.append(ticket)
            self.serve()
        }
        return promise.futureResult
    }

    private func onLoop(_ body: @escaping @Sendable () -> Void) {
        if loop.inEventLoop {
            body()
        } else {
            loop.execute(body)
        }
    }

    /// A request whose browser left gives up its place; a connection it already holds goes back through its exchange.
    func cancel(_ ticket: PoolTicket) {
        guard loop.inEventLoop else { return loop.execute { self.cancel(ticket) } }
        waiting.removeAll { $0 === ticket }
        fail(ticket, ChannelError.ioOnClosedChannel)
    }

    /// A connection whose answer ended, its HTTP client handlers in place, for the next request.
    func release(_ channel: Channel) {
        guard loop.inEventLoop else { return loop.execute { self.release(channel) } }
        guard !retired, channel.isActive else { return channel.close(promise: nil) }
        if let next = waiting.first, !next.fresh {
            waiting.removeFirst()
            return hand(channel, reused: true, to: next)
        }
        let timer = loop.scheduleTask(in: idleTimeout) { channel.close(promise: nil) }
        idle.append((channel, timer))
        serve()
    }

    /// The port no live project uses any more: idle connections close now, busy ones once their answer ends.
    func retire() {
        guard loop.inEventLoop else { return loop.execute { self.retire() } }
        retired = true
        for (channel, timer) in idle {
            timer.cancel()
            channel.close(promise: nil)
        }
        idle = []
        // A request that waits would reach the old port: it ends now, and its browser's next request goes to the new one.
        let left = waiting
        waiting = []
        for ticket in left {
            fail(ticket, ChannelError.ioOnClosedChannel)
        }
    }

    private func serve() {
        while !retired, let next = waiting.first {
            if !next.fresh, let kept = takeIdle(on: next.loop) {
                waiting.removeFirst()
                hand(kept, reused: true, to: next)
            } else if open < maxDevServerConnections {
                waiting.removeFirst()
                connect(for: next)
            } else if next.fresh, let kept = takeIdle(on: next.loop) {
                // The slot of an idle connection goes to the new one; its close calls serve again.
                kept.close(promise: nil)
                return
            } else {
                return
            }
        }
    }

    /// An idle connection on the request's loop first, so its answer needs no hop between cores; otherwise the newest on any loop.
    private func takeIdle(on preferred: EventLoop) -> Channel? {
        while !idle.isEmpty {
            let index = idle.lastIndex { $0.channel.eventLoop === preferred } ?? idle.count - 1
            let (channel, timer) = idle.remove(at: index)
            timer.cancel()
            if channel.isActive {
                return channel
            }
        }
        return nil
    }

    private func hand(_ channel: Channel, reused: Bool, to ticket: PoolTicket) {
        let promise = ticket.promise
        ticket.promise = nil
        ticket.reused = reused
        promise?.succeed(channel)
    }

    private func fail(_ ticket: PoolTicket, _ error: Error) {
        let promise = ticket.promise
        ticket.promise = nil
        promise?.fail(error)
    }

    private func connect(for ticket: PoolTicket) {
        open += 1
        ClientBootstrap(group: ticket.loop)
            .connectTimeout(devServerConnectTimeout)
            .channelInitializer { channel in
                channel.eventLoop
                    .makeCompletedFuture { try channel.pipeline.syncOperations.addHTTPClientHandlers() }
            }
            .connect(host: "127.0.0.1", port: port).hop(to: loop).assumeIsolated()
            .whenComplete { result in
                switch result {
                case let .success(channel):
                    channel.closeFuture.hop(to: self.loop).assumeIsolated().whenComplete { _ in self.closed(channel) }
                    if ticket.promise == nil {
                        // The browser left while the connection opened: it waits for the next request.
                        self.release(channel)
                    } else {
                        self.hand(channel, reused: false, to: ticket)
                    }
                case let .failure(error):
                    self.open -= 1
                    self.fail(ticket, error)
                    self.serve()
                }
            }
    }

    private func closed(_ channel: Channel) {
        open -= 1
        if let index = idle.firstIndex(where: { $0.channel === channel }) {
            idle.remove(at: index).timer.cancel()
        }
        serve()
    }
}
