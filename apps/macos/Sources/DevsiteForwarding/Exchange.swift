// One request sent to a project's dev server, or to another machine's Caddy, and its answer streamed back as it comes.
import NIOCore
import NIOHTTP1

/// Headers that describe one connection, never the request or the answer.
private let hopByHop = ["connection", "keep-alive", "proxy-connection"]

/// Where an exchange gets its connection, and where the connection goes after the answer: what differs between a dev server and another machine's Caddy. Each call but `release` comes on the browser's loop.
protocol Connector: Sendable {
    /// Headers the upstream needs on top of the browser's.
    var extraHeaders: HTTPHeaders { get }
    /// The connection to the upstream, its HTTP client handlers in place.
    func open(for exchange: Exchange) -> EventLoopFuture<Channel>
    /// A new connection for a request the upstream dropped before any answer; nil when the drop was no fault of a reused connection.
    func openAgain() -> EventLoopFuture<Channel>?
    /// Once: the answer's head came, or the exchange ended.
    func settled(_ exchange: Exchange)
    /// Takes a connection whose answer ended, and that can carry another request, with the exchange's handler gone from it. On the connection's loop.
    func release(_ connection: Channel)
}

/// The upstream may run on another event loop (a stream of the relay's connection), so each call from one side to the other runs on that side's own loop; the browser's side is its connection's loop.
package final class Exchange: @unchecked Sendable {
    package enum Outcome {
        /// The upstream's whole answer, of this status, went to the browser.
        case done(HTTPResponseStatus)
        /// No answer came.
        case failed(ForwardFailure)
        /// The upstream stopped mid-answer: the browser's connection closes.
        case broken
    }

    private let connector: any Connector
    private let downstream: ChannelHandlerContext
    /// The browser's connection, which the upstream's loop may read; its context is for the connection's own loop alone.
    private let browser: Channel
    private let onOutcome: (Outcome) -> Void
    private let version: HTTPVersion
    private let keepAlive: Bool
    /// Called once the upstream takes bytes again, so the browser's connection reads on.
    private let onWritable: () -> Void
    private var isSettled = false
    /// Whether the request may go to the upstream again, which happens once: a GET or a HEAD is safe to send twice.
    private var maySendAgain: Bool
    /// The parts already written to the upstream, kept while they may go again.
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
    /// Whether the upstream keeps its connection open after its answer.
    private var upstreamKeepsOpen = false

    init(
        request: HTTPRequestHead, downstream: ChannelHandlerContext, connector: any Connector,
        onWritable: @escaping () -> Void, onOutcome: @escaping (Outcome) -> Void,
    ) {
        self.connector = connector
        self.onWritable = onWritable
        self.downstream = downstream
        browser = downstream.channel
        self.onOutcome = onOutcome
        version = request.version
        keepAlive = request.isKeepAlive
        maySendAgain = request.method == .GET || request.method == .HEAD
        var head = request
        for name in hopByHop {
            head.headers.remove(name: name)
        }
        head.headers.add(contentsOf: connector.extraHeaders)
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
        // The browser left before the first loop turn.
        guard !over else { return }
        attach(connector.open(for: self))
    }

    private func attach(_ opening: EventLoopFuture<Channel>) {
        opening.hop(to: browser.eventLoop).assumeIsolated().whenComplete { result in
            switch result {
            case let .failure(error):
                self.end(.failed(ForwardFailure(error)))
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

    package func sendUp(_ part: HTTPClientRequestPart) {
        guard let upstream, pending.isEmpty else { return pending.append(part) }
        write(part, to: upstream)
        upstream.flush()
    }

    private func write(_ part: HTTPClientRequestPart, to channel: Channel) {
        if maySendAgain {
            sent.append(part)
        }
        if case .end = part {
            requestSent = true
        }
        channel.write(part, promise: nil)
    }

    /// Whether the browser's connection may read more of the request: the upstream takes bytes. Before the connection to it, the parts wait in `pending`.
    package var upstreamIsWritable: Bool {
        upstream?.isWritable ?? true
    }

    fileprivate var browserIsWritable: Bool {
        browser.isWritable
    }

    /// The browser takes bytes again, so the upstream's connection reads on.
    package func browserWritable() {
        answerHandler?.resumeRead()
    }

    fileprivate func upstreamWritable() {
        onWritable()
    }

    /// A browser that leaves mid-answer: the upstream's request ends with it.
    package func browserLeft() {
        over = true
        settle()
        upstream?.close(promise: nil)
    }

    /// The relay ends an exchange that waits on a machine that went to sleep.
    func abort(_ failure: ForwardFailure) {
        guard !answered else { return }
        end(.failed(failure))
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
        guard upstreamKeepsOpen, requestSent, let answerHandler else { return upstream.close(promise: nil) }
        upstream.pipeline.removeHandler(answerHandler).whenComplete { [connector] removed in
            if case .success = removed {
                connector.release(upstream)
            } else {
                upstream.close(promise: nil)
            }
        }
    }

    /// The upstream's connection closed or failed: before an answer, the upstream is gone; during one, the answer is cut.
    fileprivate func upstreamClosed() {
        guard !over else { return }
        if !answered, maySendAgain, let again = connector.openAgain() {
            maySendAgain = false
            upstream = nil
            answerHandler = nil
            requestSent = false
            pending = sent + pending
            sent = []
            return attach(again)
        }
        end(answered ? .broken : .failed(.unreachable("the connection closed before an answer")))
    }

    private func settle() {
        guard !isSettled else { return }
        isSettled = true
        connector.settled(self)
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
