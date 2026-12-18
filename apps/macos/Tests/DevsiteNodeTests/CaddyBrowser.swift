// A browser's connection to a test's real Caddy: HTTPS over HTTP/1.1 for one name, on 127.0.0.1.
@testable import DevsitePeers
import NIOCore
import NIOTransportServices

/// A TLS connection to the Caddy for the name, set up with the call.
private func openTls(to caddy: RealCaddy, name: String,
                     _ setUp: @escaping ChannelSetUp) -> EventLoopFuture<any Channel>
{
    NIOTSConnectionBootstrap(group: NIOTSEventLoopGroup.singleton).connectTimeout(.seconds(120))
        .tlsOptions(trustingAnyCertificate(of: name)).channelInitializer(setUp)
        .connect(host: "127.0.0.1", port: caddy.port)
}

extension Browser {
    convenience init(to caddy: RealCaddy, name: String) async throws {
        try await self.init { openTls(to: caddy, name: name, $0) }
    }
}

extension RealCaddy {
    /// One request on a connection of its own, which stays open after the answer.
    func visit(_ request: BrowserRequest) async throws -> Answer {
        let browser = try await Browser(to: self, name: request.host)
        defer { browser.close() }
        return try await browser.send(request)
    }

    func visit(_ host: String) async throws -> Answer {
        try await visit(BrowserRequest(host: host))
    }

    /// The raw bytes of one connection, for a WebSocket's upgrade.
    func rawConnection(name: String) async throws -> RawConnection {
        try await RawConnection { openTls(to: self, name: name, $0) }
    }
}
