// One connection to the node on 127.0.0.1: requests for a project's host go to its dev server, or to the machine where it is live, requests to the node's own address go to the API, and any other host gets a 421.
import DevsiteForwarding
import DevsiteMachine
import DevsiteNodeApi
import DevsitePeers
import Foundation
import NIOCore
import NIOHTTP1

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

    private let names: LiveNames
    private let forwarder: Forwarder
    private let api: Api
    private var mode = Mode.idle {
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

    init(names: LiveNames, forwarder: Forwarder, api: Api) {
        self.names = names
        self.forwarder = forwarder
        self.api = api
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

    private func resumeRead() {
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
        let isUpgrade = head.headers.contains(name: "upgrade")
            && head.headers[canonicalForm: "connection"].contains { $0.lowercased() == "upgrade" }
        if let name = projectName(ofHost: head.headers.first(name: "host")) {
            return route(context: context, head: head, name: name, isUpgrade: isUpgrade)
        }
        if isUpgrade {
            mode = .waiting
            return refuseUpgrade(context: context)
        }
        if api.takes(head) {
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

    /// Sends the request, or opens the tunnel of an upgrade, to where the name is live. The request's body is not read before that is known.
    private func route(context: ChannelHandlerContext, head: HTTPRequestHead, name: String, isUpgrade: Bool) {
        mode = isUpgrade ? .waiting : .finding([])
        let relayed = head.headers.contains(name: relayedHeader)
        names.find(name, relayed: relayed, on: context.eventLoop).assumeIsolated().whenSuccess { place in
            guard context.channel.isActive else { return }
            let upstream: Upstream
            switch place {
            case let .here(port): upstream = .devServer(port: port)
            case let .elsewhere(peer): upstream = .machine(name: peer.machine, ip: peer.ip)
            case let .nowhere(records, why):
                return isUpgrade
                    ? self.refuseUpgrade(context: context)
                    : self.respondOffline(context: context, head: head, name: name, others: records, why: why)
            }
            guard !isUpgrade else {
                return self.openTunnel(context: context, head: head, name: name, to: upstream)
            }
            self.forward(context: context, head: head, name: name, to: upstream)
        }
    }

    private func answerApi(context: ChannelHandlerContext, head: HTTPRequestHead, body: ByteBuffer?) {
        let sent = body.map { Data($0.readableBytesView) }
        let promise = context.eventLoop.makePromise(of: ApiAnswer.self)
        promise.completeWithTask { [api] in await api.answer(head, body: sent) }
        promise.futureResult.assumeIsolated().whenSuccess { answer in
            self.respond(
                context: context, head: head, status: answer.status, headers: answer.headers, body: answer.body,
            )
        }
    }

    /// Writes a whole answer; the rest of the request, if any, is read and dropped.
    private func respond(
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

    private func respondOffline(
        context: ChannelHandlerContext, head: HTTPRequestHead, name: String, others: [PeerRecord],
        why: [String],
    ) {
        let host = head.headers.first(name: "host") ?? ""
        let (status, page) = names.offlinePage(host: host, name: name, others: others)
        if names.markOffline(name) {
            let reasons = why.isEmpty ? "" : " (\(why.joined(separator: "; ")))"
            logError(
                "\(status) offline page for \(head.uri) at \(host)\(reasons); "
                    + "the next ones are not logged until \(name) is live",
            )
        }
        respond(
            context: context, head: head, status: .init(statusCode: status),
            headers: ["content-type": "text/html; charset=utf-8", "cache-control": "no-store"], body: page,
        )
    }

    /// The answer went out: the connection takes the next request once this one is read in full.
    private func answered(context: ChannelHandlerContext, keepAlive: Bool) {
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
}

extension RequestHandler {
    /// Sends the request to the dev server of the name here, or to the machine where the name is live, and answers for an upstream that does not.
    private func forward(context: ChannelHandlerContext, head: HTTPRequestHead, name: String, to upstream: Upstream) {
        let held = if case let .finding(held) = mode {
            held
        } else {
            [HTTPServerRequestPart]()
        }
        let exchange = forwarder.forward(head, to: upstream, from: context) { [weak self] in
            self?.resumeRead()
        } onOutcome: { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case let .done(status):
                // An answer of the dev server there shows the name is still live there; an offline page from that machine is a 404 or 503.
                if case let .machine(machine, ip) = upstream, status.code < 400 {
                    names.keepLive(name, on: Peer(machine: machine, ip: ip))
                }
                answered(context: context, keepAlive: head.isKeepAlive)
            case let .failed(failure):
                respondFailed(context: context, head: head, name: name, upstream: upstream, failure: failure)
            case .broken:
                context.close(promise: nil)
            }
        }
        mode = .proxy(exchange)
        resumeRead()
        // Parts read while the machine was looked for.
        for part in held {
            switch part {
            case let .body(chunk): exchange.sendUp(.body(.byteBuffer(chunk)))
            case .end: exchange.sendUp(.end(nil))
            case .head: break
            }
        }
    }

    private func respondFailed(
        context: ChannelHandlerContext, head: HTTPRequestHead, name: String, upstream: Upstream,
        failure: ForwardFailure,
    ) {
        let host = head.headers.first(name: "host") ?? ""
        switch upstream {
        case let .devServer(port):
            mode = .waiting
            names.stillLive(name, port: port).hop(to: context.eventLoop).assumeIsolated()
                .whenSuccess { listens in
                    guard context.channel.isActive else { return }
                    guard listens else {
                        return self.respondOffline(context: context, head: head, name: name, others: [], why: [])
                    }
                    // For this request alone: the dev server still listens, so the next request goes to it.
                    let why = "the dev server of \(host) on port \(port) did not answer: "
                        + "it was busy, or it closed the connection"
                    self.respondBadGateway(
                        context: context, head: head, why: why,
                        body: "devsite: \(why). It still runs: reload the page.\n",
                    )
                }
        case let .machine(machine, ip):
            names.forgetLive(name)
            let text = forwarder.explain(failure, host: host, machine: machine, ip: ip)
            respondBadGateway(
                context: context, head: head, why: "at \(host): \(text.trimmingCharacters(in: .newlines))", body: text,
            )
        }
    }

    private func respondBadGateway(context: ChannelHandlerContext, head: HTTPRequestHead, why: String, body: String) {
        logError("502 for \(head.uri): \(why)")
        respond(
            context: context, head: head, status: .badGateway,
            headers: ["content-type": "text/plain; charset=utf-8", "cache-control": "no-store"], body: body,
        )
    }

    /// HMR: Vite's WebSocket goes through as raw bytes once the upgrade request reaches the dev server, here or on the machine where the name is live.
    private func openTunnel(context: ChannelHandlerContext, head: HTTPRequestHead, name: String,
                            to upstream: Upstream)
    {
        forwarder.openTunnel(head, to: upstream, from: context) {
            let pipeline = context.pipeline.syncOperations
            pipeline.removeHandler(context: context, promise: nil)
            pipeline.removeHandler(name: "errors", promise: nil)
            pipeline.removeHandler(name: "decoder", promise: nil)
            pipeline.removeHandler(name: "encoder", promise: nil)
        } onFailure: { error in
            let host = head.headers.first(name: "host") ?? name
            switch upstream {
            case let .devServer(port):
                // A browser that left before the connect needs no answer, and its failure says nothing of the dev server.
                if context.channel.isActive {
                    _ = self.names.stillLive(name, port: port)
                    logError("\(host): \(error)")
                }
                context.close(promise: nil)
            case let .machine(machine, ip):
                // A browser shows no text for a refused WebSocket, so the reason goes to the log.
                let text = self.forwarder.explain(error, host: host, machine: machine, ip: ip)
                logError(text.trimmingCharacters(in: .newlines))
                self.names.forgetLive(name)
                self.refuseUpgrade(context: context)
            }
        }
    }

    /// A 503 with no body: a browser shows no text for a refused WebSocket.
    private func refuseUpgrade(context: ChannelHandlerContext) {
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
}
