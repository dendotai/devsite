// A DNS server on 127.0.0.1 in place of Tailscale's, for the real Caddy's pass to the main machine: it answers 127.0.0.1 for every name.
import NIOCore
import NIOPosix

final class DnsStandIn: Sendable {
    private let channel: any Channel
    /// `host:port`, as Caddy's `resolvers` takes it.
    let address: String

    /// replies false: a server that never replies.
    init(replies: Bool) async throws {
        channel = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(DnsAnswer(replies: replies)) }
            .bind(host: "127.0.0.1", port: 0).get()
        address = "127.0.0.1:\(channel.localAddress?.port ?? 0)"
    }

    func stop() {
        channel.close(promise: nil)
    }
}

private final class DnsAnswer: ChannelInboundHandler, Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    private let replies: Bool

    init(replies: Bool) {
        self.replies = replies
    }

    /// The question copied back, and one A record of 127.0.0.1 for the name it asks.
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let query = unwrapInboundIn(data)
        let bytes = Array(query.data.readableBytesView)
        var end = 12
        while end < bytes.count, bytes[end] != 0 {
            end += Int(bytes[end]) + 1
        }
        // The name's end, then its type and class.
        guard replies, end + 5 <= bytes.count else { return }
        let head: [UInt8] = [bytes[0], bytes[1], 0x85, 0x80, 0, 1, 0, 1, 0, 0, 0, 0]
        let record: [UInt8] = [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 0, 0, 4, 127, 0, 0, 1]
        let reply = ByteBuffer(bytes: head + bytes[12 ..< end + 5] + record)
        context.writeAndFlush(
            wrapOutboundOut(AddressedEnvelope(remoteAddress: query.remoteAddress, data: reply)), promise: nil,
        )
    }
}
