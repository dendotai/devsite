// Whether this machine serves `.internal` names (#110), asked of a DNS server and a port in place of its dnsmasq and Caddy.
@testable import DevsiteMainMachine
import NIOCore
import NIOPosix
import Testing

private let loops = MultiThreadedEventLoopGroup.singleton

/// Answers each query with one address, as its 4 or 16 bytes; with none, it gives no reply.
private final class DnsAnswers: ChannelInboundHandler, Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    private let address: [UInt8]?

    init(_ address: [UInt8]?) {
        self.address = address
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let query = unwrapInboundIn(data)
        guard let address else { return }
        let bytes = Array(query.data.readableBytesView)
        let type: UInt8 = address.count == 16 ? 28 : 1
        let head = bytes[..<2] + [0x85, 0x80, 0, 1, 0, 1, 0, 0, 0, 0]
        // The name as a pointer to the question's, then the type, the class, a TTL of 0, and the address.
        let record = [0xC0, 0x0C, 0, type, 0, 1, 0, 0, 0, 0, 0, UInt8(address.count)] + address
        let reply = AddressedEnvelope(
            remoteAddress: query.remoteAddress, data: ByteBuffer(bytes: head + bytes[12...] + record),
        )
        context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
    }
}

/// What the node finds at a machine with this Tailscale IP, whose DNS answers the address and whose Caddy is there or not.
private func serves(ip: String, dns address: [UInt8]?, caddy: Bool) async throws -> Bool {
    let dns = try await DatagramBootstrap(group: loops)
        .channelInitializer { $0.pipeline.addHandler(DnsAnswers(address)) }
        .bind(host: "127.0.0.1", port: 0).get()
    let web = caddy ? try await ServerBootstrap(group: loops).bind(host: "127.0.0.1", port: 0).get() : nil
    // Never a port that a listener here just closed: macOS can give that one to another test before the check connects.
    let caddyPort = try web.map { try #require($0.localAddress?.port) } ?? ClosedPort().port
    let env = try [
        "DEVSITE_DNSMASQ_AT": "127.0.0.1:\(#require(dns.localAddress?.port))",
        "DEVSITE_CADDY_AT": "127.0.0.1:\(caddyPort)",
    ]
    let found = await servesInternalNames(ip, on: loops.next(), env: env)
    try await dns.close()
    try await web?.close()
    return found
}

private let ipv4: [UInt8] = [100, 64, 0, 1]
private let ipv6: [UInt8] = [0xFD, 0x7A] + [UInt8](repeating: 0, count: 13) + [1]

@Test(arguments: [("100.64.0.1", ipv4), ("fd7a::1", ipv6)])
func `a machine whose DNS answers its own IP and whose Caddy accepts a connection serves names`(
    ip: String, address: [UInt8],
) async throws {
    // The node waits half a second for each answer, which a busy machine can miss; the node then asks again.
    #expect(try await eventually(within: 30) { try await serves(ip: ip, dns: address, caddy: true) })
}

@Test func `a machine whose dnsmasq gives no answer does not serve names`() async throws {
    #expect(try await !serves(ip: "100.64.0.1", dns: nil, caddy: true))
}

@Test func `a machine whose DNS answers another address does not serve names`() async throws {
    #expect(try await !serves(ip: "100.64.0.1", dns: [100, 90, 9, 9], caddy: true))
}

@Test func `a machine whose Caddy accepts no connection does not serve names`() async throws {
    #expect(try await !serves(ip: "100.64.0.1", dns: ipv4, caddy: false))
}
