// One connection to the node on 127.0.0.1: requests for a project's host go to its dev server, or to the machine where it is live, requests to the node's own address go to the API, and any other host gets a 421.
import DevsiteMachine
import DevsiteNodeApi
import NIOCore
import NIOHTTP1
import NIOPosix

final class RequestHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundIn = HTTPServerResponsePart
    typealias OutboundOut = HTTPServerResponsePart

    enum Mode {
        case idle
        /// An API request, its body read in full before the answer.
        case api(HTTPRequestHead, ByteBuffer, tooLarge: Bool)
        case proxy(Exchange)
        /// An answer went out before the request's end: the rest of the request is read and dropped.
        case draining(keepAlive: Bool)
        /// An answer waits on a lookup, or the connection becomes a tunnel or is closed: no part read now changes it.
        case waiting
        /// The machine where the name is live is looked for: the request's parts wait for the relay.
        case finding([HTTPServerRequestPart])
    }

    let core: NodeCore
    var mode = Mode.idle {
        didSet {
            if case .proxy = mode {} else {
                resumeRead()
            }
        }
    }

    /// While a request goes to a dev server that takes no more bytes, the browser's connection reads nothing more.
    private var readPending = false
    private var context: ChannelHandlerContext?
    /// Whether the request in flight ended, for an answer that goes out before its end.
    private var requestEnded = false

    init(core: NodeCore) {
        self.core = core
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    /// The context holds this handler, and so does the exchange of a browser that left.
    func handlerRemoved(context _: ChannelHandlerContext) {
        context = nil
        mode = .waiting
    }

    func read(context: ChannelHandlerContext) {
        if case let .proxy(exchange) = mode, !exchange.upstreamIsWritable {
            readPending = true
        } else if case .finding = mode {
            // The request's body waits in the browser until the machine where the name is live is found.
            readPending = true
        } else {
            context.read()
        }
    }

    func resumeRead() {
        guard readPending else { return }
        readPending = false
        context?.read()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable, case let .proxy(exchange) = mode {
            exchange.browserWritable()
        }
        context.fireChannelWritabilityChanged()
    }

    /// Parts of a pipelined request, which wait for the answer before it. The connection keeps reading meanwhile, so a browser that leaves is seen at once.
    private var queued: [HTTPServerRequestPart] = []

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        if requestEnded, !isIdle {
            return queued.append(part)
        }
        take(part, context: context)
    }

    private var isIdle: Bool {
        if case .idle = mode {
            return true
        }
        return false
    }

    private func take(_ part: HTTPServerRequestPart, context: ChannelHandlerContext) {
        switch part {
        case let .head(head):
            requestEnded = false
            onHead(context: context, head: head)
        case let .body(chunk):
            onBody(chunk)
        case .end:
            requestEnded = true
            onEnd(context: context)
        }
    }

    private func onBody(_ chunk: ByteBuffer) {
        switch mode {
        case .api(let head, var body, let tooLarge):
            if tooLarge || body.readableBytes + chunk.readableBytes > maxBody {
                mode = .api(head, body, tooLarge: true)
            } else {
                var chunk = chunk
                body.writeBuffer(&chunk)
                mode = .api(head, body, tooLarge: false)
            }
        case let .proxy(exchange):
            exchange.sendUp(.body(.byteBuffer(chunk)))
        case var .finding(held):
            held.append(.body(chunk))
            mode = .finding(held)
        default:
            break
        }
    }

    private func onEnd(context: ChannelHandlerContext) {
        switch mode {
        case let .api(head, body, tooLarge):
            mode = .waiting
            answerApi(context: context, head: head, body: tooLarge ? nil : body)
        case let .proxy(exchange):
            exchange.sendUp(.end(nil))
        case let .draining(keepAlive):
            finish(context: context, keepAlive: keepAlive)
        case var .finding(held):
            held.append(.end(nil))
            mode = .finding(held)
        default:
            break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if case let .proxy(exchange) = mode {
            exchange.browserLeft()
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    private func onHead(context: ChannelHandlerContext, head: HTTPRequestHead) {
        let name = projectName(ofHost: head.headers.first(name: "host"))
        if head.headers[canonicalForm: "connection"].contains(where: { $0.lowercased() == "upgrade" }),
           head.headers.contains(name: "upgrade")
        {
            mode = .waiting
            guard let name else { return refuseUpgrade(context: context) }
            return upgrade(context: context, head: head, name: name)
        }
        if let name {
            if let project = core.project(name), project.live {
                return proxy(context: context, head: head, name: name, port: project.port)
            }
            return relay(context: context, head: head, name: name)
        }
        if isApi(head) {
            mode = .api(head, context.channel.allocator.buffer(capacity: 0), tooLarge: false)
            return
        }
        respond(
            context: context,
            head: head,
            status: .misdirectedRequest,
            headers: ["content-type": "text/plain"],
            body: "devsite node: no project at this host\n",
        )
    }

    /// The API answers only a request sent to the node's own address, so a web page that rebinds its DNS name to 127.0.0.1 reaches none of it. A browser sends an Origin header with every cross-site POST, and the clients (the CLI, the Vite plugin, Caddy's ask) send none, so a web page cannot mark a project not live either.
    private func isApi(_ head: HTTPRequestHead) -> Bool {
        let host = head.headers.first(name: "host")
        return (host == "127.0.0.1:\(core.boundPort)" || host == "localhost:\(core.boundPort)")
            && !head.headers.contains(name: "origin")
    }

    /// Writes a whole answer; the rest of the request, if any, is read and dropped.
    func respond(
        context: ChannelHandlerContext, head request: HTTPRequestHead, status: HTTPResponseStatus,
        headers extra: HTTPHeaders, body: String,
    ) {
        var headers = extra
        if !request.isKeepAlive {
            headers.replaceOrAdd(name: "connection", value: "close")
        }
        headers.replaceOrAdd(name: "content-length", value: String(body.utf8.count))
        context.write(
            wrapOutboundOut(.head(HTTPResponseHead(version: request.version, status: status, headers: headers))),
            promise: nil,
        )
        if request.method != .HEAD, !body.isEmpty {
            context.write(
                wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(string: body)))),
                promise: nil,
            )
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        answered(context: context, keepAlive: request.isKeepAlive)
    }

    func respondOffline(
        context: ChannelHandlerContext, head: HTTPRequestHead, name: String, others: [PeerRecord],
        why: [String],
    ) {
        let host = head.headers.first(name: "host") ?? ""
        let (offline, page) = core.offlineResponse(host: host, name: name, others: others)
        // A name that went live while its question waited keeps no mark, so its next offline page is logged.
        let liveHere = core.project(name)?.live ?? false
        if !liveHere, core.loggedOffline.withLockedValue({ $0.insert(name).inserted }) {
            let reasons = why.isEmpty ? "" : " (\(why.joined(separator: "; ")))"
            logError(
                "\(offline.status.code) offline page for \(head.uri) at \(host)\(reasons); "
                    + "the next ones are not logged until \(name) is live",
            )
        }
        respond(context: context, head: head, status: offline.status, headers: offline.headers, body: page)
    }

    /// The answer went out: the connection takes the next request once this one is read in full.
    func answered(context: ChannelHandlerContext, keepAlive: Bool) {
        if requestEnded {
            finish(context: context, keepAlive: keepAlive)
        } else {
            mode = .draining(keepAlive: keepAlive)
        }
    }

    private func finish(context: ChannelHandlerContext, keepAlive: Bool) {
        mode = .idle
        guard keepAlive else { return context.close(promise: nil) }
        while isIdle || !requestEnded, !queued.isEmpty {
            take(queued.removeFirst(), context: context)
        }
    }

    private func proxy(context: ChannelHandlerContext, head: HTTPRequestHead, name: String, port: Int) {
        let pool = core.pool(port)
        let ticket = PoolTicket(loop: context.eventLoop)
        let exchange = Exchange(request: head, downstream: context, extraHeaders: [:]) {
            pool.acquire(ticket, fresh: false)
        } onOutcome: { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .done:
                answered(context: context, keepAlive: head.isKeepAlive)
            case .unreachable:
                mode = .waiting
                core.stillListens(name, port: port).hop(to: context.eventLoop).assumeIsolated().whenSuccess { listens in
                    guard context.channel.isActive else { return }
                    if listens {
                        self.respondDropped(context: context, head: head, port: port)
                    } else {
                        self.respondOffline(context: context, head: head, name: name, others: [], why: [])
                    }
                }
            case .broken:
                context.close(promise: nil)
            }
        }
        exchange.onSettled = { pool.cancel(ticket) }
        exchange.reuse = { pool.release($0) }
        // Safe to send twice, as the dev server may close a reused connection just as a request arrives.
        if head.method == .GET || head.method == .HEAD {
            exchange.retry = { ticket.reused ? pool.acquire(ticket, fresh: true) : nil }
        }
        start(exchange)
    }

    func start(_ exchange: Exchange) {
        exchange.onUpstreamWritable = { [weak self] in self?.resumeRead() }
        mode = .proxy(exchange)
        exchange.start()
    }
}

extension RequestHandler {
    /// A 502 for this request alone: the dev server still listens, so the next request goes to it.
    private func respondDropped(context: ChannelHandlerContext, head: HTTPRequestHead, port: Int) {
        let host = head.headers.first(name: "host") ?? ""
        let why = "the dev server of \(host) on port \(port) did not answer: it was busy, or it closed the connection"
        logError("502 for \(head.uri): \(why)")
        respond(
            context: context, head: head, status: .badGateway,
            headers: ["content-type": "text/plain; charset=utf-8", "cache-control": "no-store"],
            body: "devsite: \(why). It still runs: reload the page.\n",
        )
    }

    /// HMR: Vite's WebSocket goes through as raw bytes once the upgrade request reaches the dev server, here or on the machine where the name is live.
    private func upgrade(context: ChannelHandlerContext, head: HTTPRequestHead, name: String) {
        guard let project = core.project(name), project.live else {
            return relayUpgrade(context: context, head: head, name: name)
        }
        ClientBootstrap(group: context.eventLoop).connectTimeout(devServerConnectTimeout)
            .connect(host: "127.0.0.1", port: project.port).assumeIsolated()
            .whenComplete { result in
                switch result {
                case let .failure(error):
                    // A browser that left before the connect needs no answer, and its failure says nothing of the dev server.
                    if context.channel.isActive {
                        _ = self.core.stillListens(name, port: project.port)
                        logError("\(head.headers.first(name: "host") ?? name): \(error)")
                    }
                    context.close(promise: nil)
                case let .success(upstream):
                    guard context.channel.isActive else { return upstream.close(promise: nil) }
                    self.splice(context: context, upstream: upstream, first: requestHead(head))
                }
            }
    }

    /// A 503 with no body: a browser shows no text for a refused WebSocket.
    func refuseUpgrade(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "connection", value: "close")
        headers.add(name: "content-length", value: "0")
        context.write(
            wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .serviceUnavailable, headers: headers))),
            promise: nil,
        )
        // Only this side closes, as the TypeScript node's socket.end() does: bytes the browser sends after the head are read and dropped, so its next write gets no reset.
        context.writeAndFlush(wrapOutboundOut(.end(nil))).assumeIsolated()
            .whenComplete { _ in context.close(mode: .output, promise: nil) }
    }

    /// Joins this connection to the upstream's, which may run on another loop: the upstream's end joins first, then the HTTP handlers leave this connection, and from there on bytes pass both ways untouched. The decoder hands on the bytes it read past the upgrade request, after `first`, the request as the upstream reads it.
    func splice(context: ChannelHandlerContext, upstream: Channel, first: String) {
        let browserEnd = TunnelEnd(channel: context.channel)
        let upstreamEnd = TunnelEnd(channel: upstream)
        browserEnd.partner = upstreamEnd
        upstreamEnd.partner = browserEnd
        upstream.writeAndFlush(ByteBuffer(string: first), promise: nil)
        upstream.pipeline.addHandler(upstreamEnd).hop(to: context.eventLoop).assumeIsolated().whenComplete { added in
            let pipeline = context.pipeline.syncOperations
            do {
                try added.get()
                try pipeline.addHandler(browserEnd)
                pipeline.removeHandler(context: context, promise: nil)
                pipeline.removeHandler(name: "errors", promise: nil)
                pipeline.removeHandler(name: "decoder", promise: nil)
                pipeline.removeHandler(name: "encoder", promise: nil)
            } catch {
                upstream.close(promise: nil)
                context.close(promise: nil)
            }
        }
    }
}

/// An upgrade request as the dev server reads it, with the headers as the browser sent them.
func requestHead(_ head: HTTPRequestHead) -> String {
    var lines = ["\(head.method.rawValue) \(head.uri) HTTP/\(head.version.major).\(head.version.minor)"]
    for (name, value) in head.headers {
        lines.append("\(name): \(value)")
    }
    return lines.joined(separator: "\r\n") + "\r\n\r\n"
}
