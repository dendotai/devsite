// A WebSocket's bytes, passed both ways between the browser's connection and the upstream's.
import NIOCore
import NIOHTTP1

/// Joins the browser's connection to the upstream's, which may run on another loop: the upstream's end joins first, then the HTTP handlers leave the browser's connection, and from there on bytes pass both ways untouched, after `first`, the upgrade request as the upstream reads it.
func join(context: ChannelHandlerContext, upstream: Channel, first: String, leaveHttp: @escaping () -> Void) {
    let browserEnd = TunnelEnd(channel: context.channel)
    let upstreamEnd = TunnelEnd(channel: upstream)
    browserEnd.partner = upstreamEnd
    upstreamEnd.partner = browserEnd
    upstream.writeAndFlush(ByteBuffer(string: first), promise: nil)
    upstream.pipeline.addHandler(upstreamEnd).hop(to: context.eventLoop).assumeIsolated().whenComplete { added in
        do {
            try added.get()
            try context.pipeline.syncOperations.addHandler(browserEnd)
            leaveHttp()
        } catch {
            upstream.close(promise: nil)
            context.close(promise: nil)
        }
    }
}

/// An upgrade request as the upstream reads it, with the headers as the browser sent them.
func requestHead(_ head: HTTPRequestHead) -> String {
    var lines = ["\(head.method.rawValue) \(head.uri) HTTP/\(head.version.major).\(head.version.minor)"]
    for (name, value) in head.headers {
        lines.append("\(name): \(value)")
    }
    return lines.joined(separator: "\r\n") + "\r\n\r\n"
}

/// One end of a byte tunnel: what one connection reads, the other writes. Each end reads only while the other end takes bytes. The two connections may run on two event loops, so an end reaches its partner only through the partner's channel, whose calls are safe from any thread.
private final class TunnelEnd: ChannelDuplexHandler, RemovableChannelHandler, @unchecked Sendable {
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
