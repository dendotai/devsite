// One request passed to a project's dev server, or relayed to another machine's Caddy, and its answer streamed back as it comes.
import NIOCore
import NIOHTTP1

/// Headers that describe one connection, never the request or the answer.
private let hopByHop = ["connection", "keep-alive", "proxy-connection"]

/// The upstream may run on another event loop (a stream of the relay's connection), so each call from one side to the other runs on that side's own loop; the browser's side is its connection's loop.
final class Exchange: @unchecked Sendable {
    enum Outcome {
        /// The upstream's whole answer, of this status, went to the browser.
        case done(HTTPResponseStatus)
        /// No answer came: the dev server is gone (the browser gets the offline page), or the relay failed with the error.
        case unreachable(Error?)
        /// The upstream stopped mid-answer: the browser's connection closes.
        case broken
    }

    /// Opens the connection to the upstream, its HTTP client handlers in place.
    private let open: () -> EventLoopFuture<Channel>
    private let downstream: ChannelHandlerContext
    /// The browser's connection, which the upstream's loop may read; its context is for the connection's own loop alone.
    private let browser: Channel
    private let onOutcome: (Outcome) -> Void
    private let version: HTTPVersion
    private let keepAlive: Bool
    /// Called once the upstream takes bytes again, so the browser's connection reads on.
    var onUpstreamWritable: (() -> Void)?
    /// Called once, when the answer's head arrives or the exchange ends, so the relay stops tracking it. Dropped then, as it may hold this exchange.
    var onSettled: (() -> Void)?
    /// Takes the upstream's connection once its answer ends, for the next request; nil closes it.
    var reuse: (@Sendable (Channel) -> Void)?
    /// A new connection for a request the upstream dropped before any answer, when the request is safe to send again; nil when it is not. Asked once.
    var retry: (() -> EventLoopFuture<Channel>?)?
    /// The parts already written to the upstream, kept while a retry may send them again.
    private var sent: [HTTPClientRequestPart] = []
    /// Whether the request's end went to the upstream: a connection that never got it cannot carry the next request.
    private var requestSent = false
    private weak var answerHandler: AnswerHandler?
    private var upstream: Channel?
    /// Parts of the request that came before the connection to the upstream.
    private var pending: [HTTPClientRequestPart]
    private var answered = false
    private var status = HTTPResponseStatus.ok
    private var over = false
    /// Why the relay cut the exchange, given before the close it causes.
    private var abortError: Error?
    /// Whether the upstream keeps its connection open after its answer.
    private var upstreamKeepsOpen = false

    init(
        request: HTTPRequestHead, downstream: ChannelHandlerContext,
        extraHeaders: HTTPHeaders,
        open: @escaping () -> EventLoopFuture<Channel>,
        onOutcome: @escaping (Outcome) -> Void,
    ) {
        self.open = open
        self.downstream = downstream
        browser = downstream.channel
        self.onOutcome = onOutcome
        version = request.version
        keepAlive = request.isKeepAlive
        var head = request
        for name in hopByHop {
            head.headers.remove(name: name)
        }
        head.headers.add(contentsOf: extraHeaders)
        pending = [.head(head)]
    }

    func onBrowserLoop(_ body: @escaping @Sendable () -> Void) {
        if browser.eventLoop.inEventLoop {
            body()
        } else {
            browser.eventLoop.execute(body)
        }
    }

    func start() {
        // With no reuse, the answer ends with its body or its close; on a relay stream the HTTP/2 codec drops the header.
        if reuse == nil, case var .head(head) = pending.first {
            head.headers.add(name: "connection", value: "close")
            pending[0] = .head(head)
        }
        attach(open())
    }

    private func attach(_ opening: EventLoopFuture<Channel>) {
        opening.hop(to: browser.eventLoop).assumeIsolated().whenComplete { result in
            switch result {
            case let .failure(error):
                self.end(.unreachable(error))
            case let .success(channel):
                // The browser left, or the relay cut the exchange, while the connection opened.
                if self.over {
                    return channel.close(promise: nil)
                }
                self.upstream = channel
                let handler = AnswerHandler(exchange: self, loop: channel.eventLoop)
                self.answerHandler = handler
                channel.pipeline.addHandler(handler).hop(to: self.browser.eventLoop).assumeIsolated()
                    .whenComplete { added in
                        // The connection closed as the handler joined, and the exchange moved on: a retry holds the parts now.
                        guard self.upstream === channel, !self.over else { return }
                        guard case .success = added else {
                            // A reused connection the upstream closed as it was handed over: the same case as a close before the answer.
                            channel.close(promise: nil)
                            return self.upstreamClosed()
                        }
                        let parts = self.pending
                        self.pending = []
                        for part in parts {
                            self.write(part, to: channel)
                        }
                        channel.flush()
                    }
            }
        }
    }

    func sendUp(_ part: HTTPClientRequestPart) {
        guard let upstream, pending.isEmpty else { return pending.append(part) }
        write(part, to: upstream)
        upstream.flush()
    }

    private func write(_ part: HTTPClientRequestPart, to channel: Channel) {
        if retry != nil {
            sent.append(part)
        }
        if case .end = part {
            requestSent = true
        }
        channel.write(part, promise: nil)
    }

    /// Whether the browser's connection may read more of the request: the upstream takes bytes. Before the connection to it, the parts wait in `pending`.
    var upstreamIsWritable: Bool {
        upstream?.isWritable ?? true
    }

    fileprivate var browserIsWritable: Bool {
        browser.isWritable
    }

    /// The browser takes bytes again, so the upstream's connection reads on.
    func browserWritable() {
        answerHandler?.resumeRead()
    }

    fileprivate func upstreamWritable() {
        onUpstreamWritable?()
    }

    /// A browser that leaves mid-answer: the upstream's request ends with it.
    func browserLeft() {
        over = true
        settle()
        upstream?.close(promise: nil)
    }

    /// The relay ends an exchange that waits on a machine that went to sleep.
    func abort(_ error: Error) {
        guard !answered else { return }
        abortError = error
        end(.unreachable(error))
        upstream?.close(promise: nil)
    }

    fileprivate func answer(_ part: HTTPClientResponsePart) {
        guard !over else { return }
        switch part {
        case var .head(head):
            answered = true
            status = head.status
            upstreamKeepsOpen = head.isKeepAlive
            settle()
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
            end(.done(status))
            keepOrClose()
        }
    }

    private func keepOrClose() {
        guard let upstream else { return }
        guard let reuse, upstreamKeepsOpen, requestSent, let answerHandler else { return upstream.close(promise: nil) }
        upstream.pipeline.removeHandler(answerHandler).whenComplete { removed in
            if case .success = removed {
                reuse(upstream)
            } else {
                upstream.close(promise: nil)
            }
        }
    }

    /// The upstream's connection closed or failed: before an answer, the upstream is gone; during one, the answer is cut.
    fileprivate func upstreamClosed() {
        guard !over else { return }
        if !answered, abortError == nil, let again = retry?() {
            retry = nil
            upstream = nil
            answerHandler = nil
            requestSent = false
            pending = sent + pending
            sent = []
            return attach(again)
        }
        retry = nil
        end(answered ? .broken : .unreachable(abortError))
    }

    private func settle() {
        let settled = onSettled
        onSettled = nil
        settled?()
    }

    private func end(_ outcome: Outcome) {
        guard !over else { return }
        over = true
        settle()
        onOutcome(outcome)
    }
}

/// The upstream's side of an exchange. It reads only while the browser takes bytes, so a slow browser holds the answer in the upstream, not in the node.
private final class AnswerHandler: ChannelDuplexHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundIn = HTTPClientRequestPart

    private let exchange: Exchange
    /// The upstream's loop, where this handler runs.
    private let loop: EventLoop
    private var context: ChannelHandlerContext?
    private var readPending = false

    init(exchange: Exchange, loop: EventLoop) {
        self.exchange = exchange
        self.loop = loop
    }

    /// A connection that closed just before this handler joined it tells it nothing: SwiftNIO tells the handlers in place, and takes no more handlers a loop turn later. The exchange joins from the browser's loop, so it can land in that turn.
    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if !context.channel.isActive {
            let target = exchange
            target.onBrowserLoop { target.upstreamClosed() }
        }
    }

    /// The context holds this handler, which holds the exchange.
    func handlerRemoved(context _: ChannelHandlerContext) {
        context = nil
    }

    func read(context: ChannelHandlerContext) {
        if exchange.browserIsWritable {
            context.read()
        } else {
            readPending = true
        }
    }

    func resumeRead() {
        guard loop.inEventLoop else { return loop.execute { self.resumeRead() } }
        guard readPending else { return }
        readPending = false
        context?.read()
    }

    /// A read held for a slow browser goes on as the connection is kept for the next request, or that request's answer is never read. The browser's writes run on its own loop, behind the answer's parts, so the read is often held when the answer ends.
    func removeHandler(context: ChannelHandlerContext, removalToken: ChannelHandlerContext.RemovalToken) {
        if readPending {
            readPending = false
            context.read()
        }
        context.leavePipeline(removalToken: removalToken)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            let target = exchange
            target.onBrowserLoop { target.upstreamWritable() }
        }
        context.fireChannelWritabilityChanged()
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        let target = exchange
        target.onBrowserLoop { target.answer(part) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        let target = exchange
        target.onBrowserLoop { target.upstreamClosed() }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }
}

/// One end of a byte tunnel: what one connection reads, the other writes. Each end reads only while the other end takes bytes. The two connections may run on two event loops, so an end reaches its partner only through the partner's channel, whose calls are safe from any thread.
final class TunnelEnd: ChannelDuplexHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    let channel: Channel
    /// Set before either end joins its pipeline.
    weak var partner: TunnelEnd?
    private var context: ChannelHandlerContext?
    private var readPending = false

    init(channel: Channel) {
        self.channel = channel
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context _: ChannelHandlerContext) {
        context = nil
    }

    func read(context: ChannelHandlerContext) {
        if partner?.channel.isWritable ?? true {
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
        guard channel.eventLoop.inEventLoop else { return channel.eventLoop.execute { self.resumeRead() } }
        guard readPending else { return }
        readPending = false
        context?.read()
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        partner?.channel.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.channel.close(promise: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }
}
