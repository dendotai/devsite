// The requests for a name not live on this machine: each goes to the machine where the name is live, through that machine's Caddy (the relay).
import DevsiteMachine
import DevsiteNodeApi
import NIOCore
import NIOHTTP1

extension RequestHandler {
    /// A name not live here: a relayed request is served from this machine's projects only; any other goes to the machine where the name is live, found before the request's body is read.
    func relay(context: ChannelHandlerContext, head: HTTPRequestHead, name: String) {
        if head.headers.contains(name: relayedHeader) {
            return respondOffline(context: context, head: head, name: name, others: [], why: [])
        }
        mode = .finding([])
        let core = core
        let promise = context.eventLoop.makePromise(of: LiveLookup.self)
        promise.completeWithTask { await core.findLive(name) }
        promise.futureResult.assumeIsolated().whenSuccess { found in
            guard context.channel.isActive else { return }
            guard let peer = found.live else {
                return self.respondOffline(
                    context: context, head: head, name: name, others: found.records, why: found.why,
                )
            }
            self.relay(context: context, head: head, name: name, to: peer)
        }
    }

    func relay(context: ChannelHandlerContext, head: HTTPRequestHead, name: String, to peer: Peer) {
        let (relay, loop) = (core.relay, context.eventLoop)
        let host = head.headers.first(name: "host") ?? ""
        let exchange = Exchange(
            request: head, downstream: context, extraHeaders: [relayedHeader: "1"],
        ) {
            let promise = loop.makePromise(of: Channel.self)
            promise.completeWithTask { try await relay.openStream(to: peer, host: host).get() }
            return promise.futureResult
        } onOutcome: { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case let .done(status):
                // An answer of the dev server there shows the name is still live there; an offline page from that machine is a 404 or 503.
                if status.code < 400 {
                    core.keepLive(name, on: peer)
                }
                answered(context: context, keepAlive: head.isKeepAlive)
            case let .unreachable(error):
                core.forgetLive(name)
                let text = relay.explain(error as? RelayFailure ?? .unreachable, host: host, peer: peer)
                logError("502 for \(head.uri) at \(host): \(text.trimmingCharacters(in: .newlines))")
                respond(
                    context: context, head: head, status: .badGateway,
                    headers: ["content-type": "text/plain; charset=utf-8", "cache-control": "no-store"], body: text,
                )
            case .broken:
                context.close(promise: nil)
            }
        }
        relay.track(exchange, ip: peer.ip)
        exchange.onSettled = { relay.settled(exchange, ip: peer.ip) }
        let held = if case let .finding(held) = mode {
            held
        } else {
            [HTTPServerRequestPart]()
        }
        start(exchange)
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

    func relayUpgrade(context: ChannelHandlerContext, head: HTTPRequestHead, name: String) {
        if head.headers.contains(name: relayedHeader) {
            return refuseUpgrade(context: context)
        }
        let core = core
        let host = head.headers.first(name: "host") ?? ""
        let promise = context.eventLoop.makePromise(of: Result<(Channel, Peer), RelayFailure>?.self)
        promise.completeWithTask {
            guard let peer = await core.findLive(name).live else { return nil }
            return await core.relay.openTunnel(to: peer, host: host).map { ($0, peer) }.mapError { failure in
                // A browser shows no text for a refused WebSocket, so the reason goes to the log.
                logError(core.relay.explain(failure, host: host, peer: peer).trimmingCharacters(in: .newlines))
                return failure
            }
        }
        promise.futureResult.assumeIsolated().whenSuccess { opened in
            guard case let .success((upstream, _)) = opened else {
                if case .failure = opened {
                    core.forgetLive(name)
                }
                return self.refuseUpgrade(context: context)
            }
            guard context.channel.isActive else { return upstream.close(promise: nil) }
            var relayed = head
            relayed.headers.add(name: relayedHeader, value: "1")
            self.splice(context: context, upstream: upstream, first: requestHead(relayed))
        }
    }
}
