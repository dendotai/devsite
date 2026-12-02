// One request passed to a project's dev server on a connection of its own, and its answer streamed back as it comes.
import NIOCore
import NIOHTTP1
import NIOPosix

/// Headers that describe one connection, never the request or the answer.
private let hopByHop = ["connection", "keep-alive", "proxy-connection"]

final class Exchange {
    enum Outcome {
        /// The dev server's whole answer went to the browser.
        case done
        /// No answer came, as the dev server is gone: the browser gets the offline page.
        case unreachable
        /// The dev server stopped mid-answer: the browser's connection closes.
        case broken
    }

    private let core: NodeCore
    private let port: Int
    private let downstream: ChannelHandlerContext
    private let onOutcome: (Outcome) -> Void
    private let version: HTTPVersion
    private let keepAlive: Bool
    /// Called once the dev server takes bytes again, so the browser's connection reads on.
    var onDevServerWritable: (() -> Void)?
    private weak var answerHandler: AnswerHandler?
    private var upstream: Channel?
    /// Parts of the request that came before the connection to the dev server.
    private var pending: [HTTPClientRequestPart]
    private var answered = false
    private var over = false
    private var left = false

    init(
        core: NodeCore, port: Int, request: HTTPRequestHead, downstream: ChannelHandlerContext,
        onOutcome: @escaping (Outcome) -> Void,
    ) {
        self.core = core
        self.port = port
        self.downstream = downstream
        self.onOutcome = onOutcome
        version = request.version
        keepAlive = request.isKeepAlive
        var head = request
        for name in hopByHop {
            head.headers.remove(name: name)
        }
        // One request per connection, so the dev server's answer ends with its body or its close.
        head.headers.add(name: "connection", value: "close")
        pending = [.head(head)]
    }

    func start() {
        ClientBootstrap(group: core.loop)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHTTPClientHandlers() }
            }
            .connect(host: "127.0.0.1", port: port)
            .assumeIsolated()
            .whenComplete { result in
                switch result {
                case .failure:
                    // A browser that left says nothing about the dev server.
                    if !self.left {
                        self.end(.unreachable)
                    }
                case let .success(channel):
                    if self.left {
                        return channel.close(promise: nil)
                    }
                    self.upstream = channel
                    let handler = AnswerHandler(exchange: self)
                    self.answerHandler = handler
                    do {
                        try channel.pipeline.syncOperations.addHandler(handler)
                    } catch {
                        channel.close(promise: nil)
                        return self.end(.unreachable)
                    }
                    for part in self.pending {
                        channel.write(part, promise: nil)
                    }
                    self.pending = []
                    channel.flush()
                }
            }
    }

    func sendUp(_ part: HTTPClientRequestPart) {
        guard let upstream else { return pending.append(part) }
        upstream.writeAndFlush(part, promise: nil)
    }

    /// Whether the browser's connection may read more of the request: the dev server takes bytes. Before the connection to it, the parts wait in `pending`.
    var devServerIsWritable: Bool {
        upstream?.isWritable ?? true
    }

    fileprivate var browserIsWritable: Bool {
        downstream.channel.isWritable
    }

    /// The browser takes bytes again, so the dev server's connection reads on.
    func browserWritable() {
        answerHandler?.resumeRead()
    }

    fileprivate func devServerWritable() {
        onDevServerWritable?()
    }

    /// A browser that leaves mid-answer: the dev server's request ends with it.
    func browserLeft() {
        left = true
        over = true
        upstream?.close(promise: nil)
    }

    fileprivate func answer(_ part: HTTPClientResponsePart) {
        guard !over else { return }
        switch part {
        case var .head(head):
            answered = true
            for name in hopByHop {
                head.headers.remove(name: name)
            }
            if !keepAlive {
                head.headers.add(name: "connection", value: "close")
            }
            let response = HTTPResponseHead(version: version, status: head.status, headers: head.headers)
            downstream.write(NIOAny(HTTPServerResponsePart.head(response)), promise: nil)
        case let .body(chunk):
            downstream.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(chunk))), promise: nil)
        case .end:
            downstream.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
            // The outcome first: a close on this loop reports the closed connection at once.
            end(.done)
            upstream?.close(promise: nil)
        }
    }

    /// The dev server's connection closed or failed: before an answer, the dev server is gone; during one, the answer is cut.
    fileprivate func upstreamClosed() {
        guard !over else { return }
        end(answered ? .broken : .unreachable)
    }

    private func end(_ outcome: Outcome) {
        guard !over else { return }
        over = true
        onOutcome(outcome)
    }
}

/// The dev server's side of an exchange. It reads only while the browser takes bytes, so a slow browser holds the answer in the dev server, not in the node.
private final class AnswerHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundIn = HTTPClientRequestPart

    private let exchange: Exchange
    private var context: ChannelHandlerContext?
    private var readPending = false

    init(exchange: Exchange) {
        self.exchange = exchange
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func read(context: ChannelHandlerContext) {
        if exchange.browserIsWritable {
            context.read()
        } else {
            readPending = true
        }
    }

    func resumeRead() {
        guard readPending else { return }
        readPending = false
        context?.read()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            exchange.devServerWritable()
        }
        context.fireChannelWritabilityChanged()
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        exchange.answer(unwrapInboundIn(data))
    }

    func channelInactive(context: ChannelHandlerContext) {
        exchange.upstreamClosed()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }
}

/// One end of a byte tunnel: what one connection reads, the other writes. Each end reads only while the other end takes bytes.
final class TunnelEnd: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    weak var partner: TunnelEnd?
    /// Both ends join before the HTTP decoder hands on its bytes, so a read always finds the other end.
    private var context: ChannelHandlerContext?
    private var readPending = false

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context _: ChannelHandlerContext) {
        context = nil
    }

    func read(context: ChannelHandlerContext) {
        if partner?.context?.channel.isWritable ?? true {
            context.read()
        } else {
            readPending = true
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            partner?.resumeRead()
        }
        context.fireChannelWritabilityChanged()
    }

    private func resumeRead() {
        guard readPending else { return }
        readPending = false
        context?.read()
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        partner?.send(unwrapInboundIn(data))
    }

    func channelReadComplete(context _: ChannelHandlerContext) {
        partner?.context?.flush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.context?.close(promise: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    private func send(_ bytes: ByteBuffer) {
        context?.writeAndFlush(wrapOutboundOut(bytes), promise: nil)
    }
}
