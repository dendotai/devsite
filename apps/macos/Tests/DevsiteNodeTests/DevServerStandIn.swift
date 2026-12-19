// A stand-in dev server on 127.0.0.1, which also stands in for any other HTTP program on a port: it counts its connections, and a test says what it answers.
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

/// What the stand-in dev server does with one request.
enum Reply: Sendable {
    case answer
    case text(String)
    /// A `200` whose body is this many bytes, as a large module of a page.
    case answerBytes(Int)
    /// An answer with no body.
    case status(HTTPResponseStatus, HTTPHeaders)
    /// The connection closes with no answer, as a dev server that drops it.
    case close
    /// The connection closes in the middle of the answer, after `partial`.
    case cut
    /// The answer waits for `release()`.
    case hold
}

struct DevServerRequest: Sendable {
    /// Which request of its connection it is, from 1.
    let nth: Int
    let head: HTTPRequestHead
    let body: String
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

/// A dev server on a port of 127.0.0.1 that answers each request `200 ok` with keep-alive, after `delay`. reply: what it does with a connection's nth request (from 1) and its method. An upgrade request gets a 101, and the connection then sends back each byte it gets.
final class DevServer: @unchecked Sendable {
    private let channel: Channel
    let port: Int
    let counts = NIOLockedValueBox(DevServerCounts())
    private let held = NIOLockedValueBox<[@Sendable () -> Void]>([])
    private let connections = NIOLockedValueBox<[any Channel]>([])

    convenience init() throws {
        try self.init(delay: .zero)
    }

    convenience init(delay: TimeAmount) throws {
        try self.init(delay: delay, answering: { _ in .answer })
    }

    convenience init(reply: @escaping @Sendable (_ nth: Int, _ method: String) -> Reply) throws {
        try self.init { reply($0.nth, $0.head.method.rawValue) }
    }

    /// Each answer names the dev server, the path, and the host: `web /src/main.ts host=web.internal`.
    convenience init(named name: String) throws {
        try self.init { .text("\(name) \($0.head.uri) host=\($0.head.headers.first(name: "host") ?? "")") }
    }

    /// `ok`, except at 3 paths: `/wait` gets no answer, at `/drop` it closes the connection with no answer, and at `/cut` in the middle of one.
    static func failing() throws -> DevServer {
        try DevServer { request in
            switch request.head.uri {
            case "/wait": .hold
            case "/drop": .close
            case "/cut": .cut
            default: .answer
            }
        }
    }

    convenience init(answering: @escaping @Sendable (DevServerRequest) -> Reply) throws {
        try self.init(delay: .zero, answering: answering)
    }

    init(delay: TimeAmount, answering: @escaping @Sendable (DevServerRequest) -> Reply) throws {
        let counting = counts
        let holding = held
        let accepted = connections
        let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                accepted.withLockedValue { $0.append(channel) }
                return channel.eventLoop.makeCompletedFuture {
                    let pipeline = channel.pipeline.syncOperations
                    try pipeline.addHandler(HTTPResponseEncoder())
                    try pipeline.addHandler(ByteToMessageHandler(HTTPRequestDecoder()))
                    try pipeline.addHandler(DevServerConnection(
                        delay: delay, answering: answering, counts: counting, held: holding,
                    ))
                }
            }
        channel = try onOwnPort { try bootstrap.bind(host: "127.0.0.1", port: $0).wait() }
        port = channel.localAddress?.port ?? 0
    }

    deinit {
        channel.close(promise: nil)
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

    /// Expects so many requests to wait for `release()`, now or soon, while the visit that should reach it waits: a visit that ends first fails the test with its answer, so the failure says why the request never came.
    func expectHolding(_ count: Int, while visit: Task<Answer, any Error>) async {
        let ended = NIOLockedValueBox<Result<Answer, any Error>?>(nil)
        let watch = Task {
            let result = await visit.result
            ended.withLockedValue { $0 = result }
        }
        defer { watch.cancel() }
        _ = await eventually(within: 60) { heldCount == count || ended.withLockedValue { $0 } != nil }
        if heldCount == count {
            return
        }
        switch ended.withLockedValue({ $0 }) {
        case let .success(answer):
            Issue.record("the visit ended before it reached the dev server: \(answer.status) \(answer.body)")
        case let .failure(error):
            Issue.record("the visit failed before it reached the dev server: \(error)")
        case nil:
            Issue.record("no visit reached the dev server within 60 s")
        }
    }

    /// As above, for a request sent on a raw connection.
    func expectHolding(_ count: Int, while connection: RawConnection) async {
        _ = await eventually(within: 60) { heldCount == count || connection.answerSoFar != nil }
        if heldCount == count {
            return
        }
        Issue.record(connection.answerSoFar.map { "the request ended before it reached the dev server: \($0)" }
            ?? "no request reached the dev server within 60 s")
    }

    func stop() {
        channel.close(promise: nil)
    }

    /// As `stop`, and returns once its port refuses a connection and each connection it took is closed, as when its process ended.
    func end() async {
        try? await channel.close()
        for connection in connections.withLockedValue({ $0 }) {
            try? await connection.close()
        }
    }
}

private final class DevServerConnection: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let delay: TimeAmount
    private let answering: @Sendable (DevServerRequest) -> Reply
    private let counts: NIOLockedValueBox<DevServerCounts>
    private let held: NIOLockedValueBox<[@Sendable () -> Void]>
    private var nth = 0
    private var head: HTTPRequestHead?
    private var body = ""

    init(
        delay: TimeAmount, answering: @escaping @Sendable (DevServerRequest) -> Reply,
        counts: NIOLockedValueBox<DevServerCounts>, held: NIOLockedValueBox<[@Sendable () -> Void]>,
    ) {
        self.delay = delay
        self.answering = answering
        self.counts = counts
        self.held = held
    }

    func channelActive(context: ChannelHandlerContext) {
        counts.withLockedValue { counts in
            counts.open += 1
            counts.opened += 1
            counts.maxOpen = max(counts.maxOpen, counts.open)
        }
        // A connection that became a WebSocket has this handler no more, so its end is counted here.
        context.channel.closeFuture.whenComplete { [counts] _ in
            counts.withLockedValue { counts in
                counts.open -= 1
                counts.closed += 1
            }
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            self.head = head
            body = ""
        case let .body(chunk):
            body += String(buffer: chunk)
        case .end:
            guard let head else { return }
            if head.headers.contains(name: "upgrade") {
                return becomeEcho(context: context)
            }
            nth += 1
            counts.withLockedValue { $0.methods.append(head.method.rawValue) }
            reply(answering(DevServerRequest(nth: nth, head: head, body: body)), context: context)
        }
    }

    private func reply(_ reply: Reply, context: ChannelHandlerContext) {
        switch reply {
        case .answer:
            answer(context: context, after: delay, body: "ok")
        case let .text(text):
            answer(context: context, after: delay, body: text)
        case let .answerBytes(count):
            answer(context: context, after: delay, body: String(repeating: "x", count: count))
        case let .status(status, headers):
            send(context: context, status, headers, body: "")
        case .close:
            context.close(promise: nil)
        case .cut:
            let answerHead = HTTPResponseHead(version: .http1_1, status: .ok, headers: ["content-length": "1000"])
            context.write(wrapOutboundOut(.head(answerHead)), promise: nil)
            let sent = context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: "partial")))))
            // The pause lets the node pass the first bytes on before the end.
            let channel = context.channel
            sent.whenComplete { _ in
                channel.eventLoop.scheduleTask(in: .milliseconds(20)) { channel.close(promise: nil) }
            }
        case .hold:
            let loop = context.eventLoop
            let answer = NIOLoopBound(self, eventLoop: loop)
            let bound = NIOLoopBound(context, eventLoop: loop)
            held.withLockedValue {
                $0.append { loop.execute { answer.value.answer(context: bound.value, after: .zero, body: "ok") } }
            }
        }
    }

    private func answer(context: ChannelHandlerContext, after delay: TimeAmount, body text: String) {
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        let handler = NIOLoopBound(self, eventLoop: context.eventLoop)
        context.eventLoop.scheduleTask(in: delay) {
            handler.value.send(context: bound.value, .ok, [:], body: text)
        }
    }

    private func send(
        context: ChannelHandlerContext, _ status: HTTPResponseStatus, _ extra: HTTPHeaders, body text: String,
    ) {
        var headers = extra
        headers.add(name: "content-length", value: String(text.utf8.count))
        let answerHead = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(answerHead)), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: text)))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    /// The 101 of an HMR WebSocket; from there on the connection carries raw bytes.
    private func becomeEcho(context: ChannelHandlerContext) {
        counts.withLockedValue { $0.upgrades += 1 }
        let headers: HTTPHeaders = ["connection": "Upgrade", "upgrade": "websocket"]
        let answerHead = HTTPResponseHead(version: .http1_1, status: .switchingProtocols, headers: headers)
        context.writeAndFlush(wrapOutboundOut(.head(answerHead)), promise: nil)
        let pipeline = context.pipeline.syncOperations
        do {
            try pipeline.addHandler(Echo(), position: .after(self))
            let decoder = try pipeline.context(handlerType: ByteToMessageHandler<HTTPRequestDecoder>.self)
            let encoder = try pipeline.context(handlerType: HTTPResponseEncoder.self)
            for http in [decoder, encoder, context] {
                pipeline.removeHandler(context: http, promise: nil)
            }
        } catch {
            context.close(promise: nil)
        }
    }
}

private final class Echo: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}
