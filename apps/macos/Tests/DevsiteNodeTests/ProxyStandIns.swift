// The parts of the proxy tests: a node on a free port of 127.0.0.1 with a scratch home, a stand-in dev server that counts its connections, and a browser's connections to the node.
@testable import DevsiteNode
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// The node's own listener and request handling, with no tailnet: a name not live here gets the offline page. An idle connection to a dev server stays a minute, so a test the machine slows down never meets the idle limit by chance.
final class TestNode {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let home: String
    let core: NodeCore
    private let channel: Channel
    let port: Int

    convenience init() throws {
        try self.init(idleMilliseconds: 60000)
    }

    init(idleMilliseconds: Int) throws {
        home = FileManager.default.temporaryDirectory.appending(path: "devsite-node-\(UUID().uuidString)").path
        core = NodeCore(
            loop: group.next(),
            env: ["DEVSITE_USER_HOME": home, "DEVSITE_DEV_SERVER_IDLE_MS": String(idleMilliseconds)],
        )
        channel = try listen(core: core, group: group, port: 0)
        port = channel.localAddress?.port ?? 0
    }

    /// A start of the project's dev server on the port, as the Vite plugin registers it.
    func register(_ name: String, port: Int) throws {
        let today = ISO8601DateFormatter().string(from: Date()).prefix(10)
        try core.loop.submit { [core] in
            core.register(name, Project(
                project: name, port: port, folder: "/Users/me/\(name)", machine: core.machine, live: true,
                lastUsed: String(today), devsiteVersion: "0.0.0", startCommand: nil,
            ))
        }.wait()
    }

    /// Requests that wait in the node for a connection to the dev server on the port.
    func waiting(port: Int) throws -> Int {
        try core.loop.submit { [core] in core.pool(port).waiting.count }.wait()
    }

    func isLive(_ name: String) throws -> Bool {
        try core.loop.submit { [core] in core.state.projects[name]?.live ?? false }.wait()
    }

    func stop() {
        channel.close(promise: nil)
        try? FileManager.default.removeItem(atPath: home)
    }
}

/// What the stand-in dev server does with one request.
enum Reply: Sendable {
    case answer
    /// The connection closes with no answer, as a dev server that drops it.
    case close
    /// The answer waits for `release()`.
    case hold
}

struct DevServerCounts {
    var open = 0
    var maxOpen = 0
    /// Connections the dev server accepted in all.
    var opened = 0
    var closed = 0
    var upgrades = 0
    /// Each request's method, in arrival order.
    var methods: [String] = []
}

/// A dev server on a free port of 127.0.0.1 that answers each request `200 ok` with keep-alive, after `delay`. reply: what it does with a connection's nth request (from 1) and its method. An upgrade request gets a 101 and the connection stays open.
final class DevServer: @unchecked Sendable {
    private let channel: Channel
    let port: Int
    let counts = NIOLockedValueBox(DevServerCounts())
    private let held = NIOLockedValueBox<[@Sendable () -> Void]>([])

    convenience init() throws {
        try self.init(delay: .zero) { _, _ in .answer }
    }

    convenience init(delay: TimeAmount) throws {
        try self.init(delay: delay) { _, _ in .answer }
    }

    convenience init(reply: @escaping @Sendable (_ nth: Int, _ method: String) -> Reply) throws {
        try self.init(delay: .zero, reply: reply)
    }

    init(delay: TimeAmount, reply: @escaping @Sendable (_ nth: Int, _ method: String) -> Reply) throws {
        let counting = counts
        let holding = held
        channel = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false, withErrorHandling: false)
                    .flatMap {
                        channel.pipeline.addHandler(DevServerConnection(
                            delay: delay, reply: reply, counts: counting, held: holding,
                        ))
                    }
            }
            .bind(host: "127.0.0.1", port: 0).wait()
        port = channel.localAddress?.port ?? 0
    }

    /// Answers every held request.
    func release() {
        for answer in held.withLockedValue({ held in defer { held = [] }; return held }) {
            answer()
        }
    }

    /// Requests that wait for `release()`.
    var heldCount: Int {
        held.withLockedValue(\.count)
    }

    func stop() {
        channel.close(promise: nil)
    }
}

private final class DevServerConnection: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let delay: TimeAmount
    private let reply: @Sendable (Int, String) -> Reply
    private let counts: NIOLockedValueBox<DevServerCounts>
    private let held: NIOLockedValueBox<[@Sendable () -> Void]>
    private var nth = 0
    private var head: HTTPRequestHead?

    init(
        delay: TimeAmount, reply: @escaping @Sendable (Int, String) -> Reply,
        counts: NIOLockedValueBox<DevServerCounts>, held: NIOLockedValueBox<[@Sendable () -> Void]>,
    ) {
        self.delay = delay
        self.reply = reply
        self.counts = counts
        self.held = held
    }

    func channelActive(context: ChannelHandlerContext) {
        counts.withLockedValue { counts in
            counts.open += 1
            counts.opened += 1
            counts.maxOpen = max(counts.maxOpen, counts.open)
        }
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        counts.withLockedValue { counts in
            counts.open -= 1
            counts.closed += 1
        }
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            self.head = head
            if head.headers.contains(name: "upgrade") {
                counts.withLockedValue { $0.upgrades += 1 }
                let headers: HTTPHeaders = ["connection": "Upgrade", "upgrade": "websocket"]
                context.writeAndFlush(
                    wrapOutboundOut(.head(HTTPResponseHead(
                        version: .http1_1,
                        status: .switchingProtocols,
                        headers: headers,
                    ))),
                    promise: nil,
                )
            }
        case .body:
            break
        case .end:
            guard let head, !head.headers.contains(name: "upgrade") else { return }
            nth += 1
            counts.withLockedValue { $0.methods.append(head.method.rawValue) }
            switch reply(nth, head.method.rawValue) {
            case .answer:
                answer(context: context, after: delay)
            case .close:
                context.close(promise: nil)
            case .hold:
                let loop = context.eventLoop
                let answer = NIOLoopBound(self, eventLoop: loop)
                let bound = NIOLoopBound(context, eventLoop: loop)
                held.withLockedValue {
                    $0.append { loop.execute { answer.value.answer(context: bound.value, after: .zero) } }
                }
            }
        }
    }

    private func answer(context: ChannelHandlerContext, after delay: TimeAmount) {
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.eventLoop.scheduleTask(in: delay) {
            let later = bound.value
            let body = later.channel.allocator.buffer(string: "ok")
            let headers: HTTPHeaders = ["content-length": "2"]
            later.write(
                NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
                promise: nil,
            )
            later.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(body))), promise: nil)
            later.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
        }
    }
}

/// A port no server listens on, held while the test runs: a socket bound with no listen refuses every connect, and no other test gets the port from the OS.
final class ClosedPort {
    private let socket: Int32
    let port: Int

    init() throws {
        let opened = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                Darwin.bind(opened, address, length) == 0 && getsockname(opened, address, &length) == 0
            }
        }
        guard bound else {
            Darwin.close(opened)
            throw IOError(errnoCode: errno, reason: "bind")
        }
        socket = opened
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    deinit {
        Darwin.close(socket)
    }
}

struct Answer {
    let status: Int
    let body: String
}

/// One connection of a browser (or of Caddy) to the node: requests one after another, each answer read in full.
final class Browser: @unchecked Sendable {
    let channel: Channel
    private let answers: Answers

    init(nodePort: Int) async throws {
        let collector = Answers()
        answers = collector
        channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers().flatMap { channel.pipeline.addHandler(collector) }
            }
            .connect(host: "127.0.0.1", port: nodePort).get()
    }

    func get(host: String) async throws -> Answer {
        try await request(.GET, host: host)
    }

    func request(_ method: HTTPMethod, host: String) async throws -> Answer {
        let future = channel.eventLoop.flatSubmit { [channel, answers] in
            let promise = channel.eventLoop.makePromise(of: Answer.self)
            answers.waiting.append(promise)
            var head = HTTPRequestHead(version: .http1_1, method: method, uri: "/")
            head.headers.add(name: "host", value: host)
            if method == .POST {
                head.headers.add(name: "content-length", value: "0")
            }
            channel.write(HTTPClientRequestPart.head(head), promise: nil)
            channel.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
            return promise.futureResult
        }
        return try await future.get()
    }

    func close() {
        channel.close(promise: nil)
    }
}

private final class Answers: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    /// On the channel's loop.
    var waiting: [EventLoopPromise<Answer>] = []
    private var status = 0
    private var body = ""

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            status = Int(head.status.code)
            body = ""
        case let .body(chunk):
            body += String(buffer: chunk)
        case .end:
            if !waiting.isEmpty {
                waiting.removeFirst().succeed(Answer(status: status, body: body))
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        for promise in waiting {
            promise.fail(ChannelError.ioOnClosedChannel)
        }
        waiting = []
        context.fireChannelInactive()
    }
}

/// An HMR WebSocket through the node: the upgrade request, then the connection stays open once the 101 arrives.
func openWebSocket(nodePort: Int, host: String) async throws -> Channel {
    let switched = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
    let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .channelInitializer { $0.pipeline.addHandler(SwitchedReader(switched)) }
        .connect(host: "127.0.0.1", port: nodePort).get()
    let request = "GET /hmr HTTP/1.1\r\nHost: \(host)\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n"
    try await channel.writeAndFlush(ByteBuffer(string: request))
    try await switched.futureResult.get()
    return channel
}

private final class SwitchedReader: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let switched: EventLoopPromise<Void>
    private var read = ""

    init(_ switched: EventLoopPromise<Void>) {
        self.switched = switched
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        read += String(buffer: unwrapInboundIn(data))
        if read.hasPrefix("HTTP/1.1 101") {
            switched.succeed(())
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        switched.fail(ChannelError.ioOnClosedChannel)
        context.fireChannelInactive()
    }
}

/// Polls until the condition holds, for up to the limit.
func eventually(within seconds: Double, _ condition: () throws -> Bool) async rethrows -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if try condition() {
            return true
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return try condition()
}
