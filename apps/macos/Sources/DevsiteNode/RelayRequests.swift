// The requests for a name not live on this machine: the machine where the name is live is looked for, then the request is relayed there.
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
        findLive(name, context: context) { found in
            guard context.channel.isActive else { return }
            guard let peer = found.live else {
                return self.respondOffline(
                    context: context, head: head, name: name, others: found.records, why: found.why,
                )
            }
            self.forward(context: context, head: head, name: name, to: .machine(name: peer.machine, ip: peer.ip))
        }
    }

    func relayUpgrade(context: ChannelHandlerContext, head: HTTPRequestHead, name: String) {
        if head.headers.contains(name: relayedHeader) {
            return refuseUpgrade(context: context)
        }
        findLive(name, context: context) { found in
            guard let peer = found.live else { return self.refuseUpgrade(context: context) }
            self.openTunnel(context: context, head: head, name: name, to: .machine(name: peer.machine, ip: peer.ip))
        }
    }

    private func findLive(
        _ name: String, context: ChannelHandlerContext, then: @escaping (LiveLookup) -> Void,
    ) {
        let core = core
        let promise = context.eventLoop.makePromise(of: LiveLookup.self)
        promise.completeWithTask { await core.findLive(name) }
        promise.futureResult.assumeIsolated().whenSuccess(then)
    }
}
