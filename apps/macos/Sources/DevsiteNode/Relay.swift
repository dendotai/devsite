// The relay (#109): a request for a name live on another machine goes over HTTPS to that machine's Caddy, never to its dev server, which stays on 127.0.0.1 behind the LAN guard (ADR 0002). Every machine serves from one CA root (#104), so this machine's root checks the other machine's certificate. Network.framework makes the TLS connection (ADR 0006).
import Foundation
import Network
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP2
import NIOTransportServices
import Security

/// The receiving node serves a request with this header from its own projects only, so two nodes never pass one request back and forth.
public let relayedHeader = "devsite-relayed"

/// This machine's own Caddy answers in 3–12 ms; the limit only ends the wait on a hung Caddy.
private let adminSeconds = 2.0
/// The limit holds for the whole call, not for each packet.
private let adminSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = adminSeconds
    return URLSession(configuration: config)
}()

/// A machine that sleeps or left the tailnet drops the packets, so a relay whose TLS handshake does not end in this time gives up. The answer has no limit, as a dev server can take long to build a page, while that machine answers (SilenceWatch). The connect, TLS, and the first SETTINGS frame take 3 round trips, about 0.6 s when Tailscale carries the path through a relay server, and a lost SYN adds 1 s (#271).
private let connectMilliseconds: Int64 = 2500

/// noRoot: the node cannot read this machine's CA root. root: another CA root signed the certificate. tls: the handshake failed for another reason (a name the certificate does not hold, an alert from that Caddy). unreachable: no answer. gone: that machine closed its heartbeat connection while the request waited.
enum RelayFailure: Error {
    case noRoot
    case root
    case tls(String)
    case unreachable
    case gone
}

/// The DER bytes of a PEM certificate.
private func der(ofPem pem: String) -> Data? {
    let body = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
    return Data(base64Encoded: body)
}

/// Why the check of a certificate failed, for the page the browser gets.
private func failure(ofTrust error: CFError?) -> RelayFailure {
    let code = error.map { CFErrorGetCode($0) } ?? 0
    switch OSStatus(code) {
    case errSecHostNameMismatch:
        return .tls("ERR_TLS_CERT_ALTNAME_INVALID")
    case errSecCertificateExpired, errSecCertificateNotValidYet:
        return .tls("CERT_HAS_EXPIRED")
    default:
        return .root
    }
}

/// The bytes the other machine's Caddy may send before the relay reads them, as Chrome allows: 6 MB on one stream, 15 MB on the whole connection. With HTTP/2's default of 64 KiB on the connection, a page's large modules share 64 KiB for each round trip over the tailnet, and they stall for seconds (#269).
private let streamWindowBytes = 6 * 1024 * 1024
private let connectionWindowBytes = 15 * 1024 * 1024

private let http2Connection = {
    var config = NIOHTTP2Handler.ConnectionConfiguration()
    let streamWindow = HTTP2Setting(parameter: .initialWindowSize, value: streamWindowBytes)
    config.initialSettings = nioDefaultSettings + [streamWindow]
    config.targetWindowSize = connectionWindowBytes
    return config
}()

private let http2Stream = {
    var config = NIOHTTP2Handler.StreamConfiguration()
    config.targetWindowSize = streamWindowBytes
    return config
}()

/// The HTTP/2 connection a page's requests for one name share (#269), so a page's burst costs one TLS handshake, not one for each request. A request past that Caddy's stream limit waits in NIOHTTP2 for a free stream.
private final class Link: @unchecked Sendable {
    let ip: String
    let watch: SilenceWatch
    /// Set once, under the lock of `links`, before any other thread reads it.
    var connecting: Task<Result<(channel: Channel, streams: NIOHTTP2Handler.StreamMultiplexer), RelayFailure>, Never>!

    init(ip: String, watch: SilenceWatch) {
        self.ip = ip
        self.watch = watch
    }
}

/// Completes once Caddy's first SETTINGS frame arrives. Before it, NIOHTTP2 does not know Caddy's stream limit, so a burst's streams past it go out, and Caddy refuses them.
private final class FirstSettings: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTP2Frame

    private let arrived: EventLoopPromise<Void>

    init(_ arrived: EventLoopPromise<Void>) {
        self.arrived = arrived
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .settings(.settings) = unwrapInboundIn(data).payload {
            arrived.succeed()
        }
        context.fireChannelRead(data)
    }

    func channelInactive(context: ChannelHandlerContext) {
        arrived.fail(ChannelError.ioOnClosedChannel)
        context.fireChannelInactive()
    }
}

final class Relay: Sendable {
    private let env: [String: String]
    /// Each name's connection runs on the next loop, so the pages of two sites do not share a core (#278).
    private let group = NIOTSEventLoopGroup(loopCount: System.coreCount)
    /// Read once and kept until another root signs a certificate, as `init --ca -` can replace this machine's root.
    private let root = NIOLockedValueBox<Data?>(nil)
    /// The HTTP/2 connection to each Caddy, by IP and name, which every request for that name shares until that Caddy closes it.
    private let links = NIOLockedValueBox<[String: Link]>([:])
    /// The exchanges sent to each machine that have no answer yet, by its IP.
    private let waiting = NIOLockedValueBox<[String: [ObjectIdentifier: Exchange]]>([:])

    init(env: [String: String]) {
        self.env = env
    }

    /// Every machine's Caddy listens on 443; DEVSITE_PEER_CADDY_PORT gives the test's stand-in Caddy its port.
    var caddyPort: Int {
        env["DEVSITE_PEER_CADDY_PORT"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } ?? 443
    }

    /// DEVSITE_RELAY_SILENCE_MS shortens it in tests.
    private var silence: TimeAmount {
        .milliseconds(env["DEVSITE_RELAY_SILENCE_MS"].flatMap(Int64.init) ?? relaySilenceMilliseconds)
    }

    private func readRoot() async -> Data? {
        if let kept = root.withLockedValue({ $0 }) {
            return kept
        }
        // DEVSITE_CADDY_ADMIN points at a mock of the admin API in tests.
        let admin = env["DEVSITE_CADDY_ADMIN"] ?? "http://localhost:2019"
        guard let url = URL(string: "\(admin)/pki/ca/local") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: adminSeconds)
        // Caddy's admin API answers 403 to a request with an empty origin.
        request.setValue(admin, forHTTPHeaderField: "origin")
        guard let (data, response) = try? await adminSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pem = body["root_certificate"] as? String, let bytes = der(ofPem: pem)
        else { return nil }
        root.withLockedValue { $0 = bytes }
        return bytes
    }

    /// A stream for one request on the HTTP/2 connection to the peer's Caddy for the name the browser asked, carrying HTTP/1 parts as the exchange writes and reads them. The failure, when it comes, names why.
    func openStream(to peer: Peer, host: String) async -> Result<Channel, RelayFailure> {
        let key = linkKey(peer, host)
        let link = links.withLockedValue { links in
            if let link = links[key] {
                return link
            }
            let link = Link(ip: peer.ip, watch: SilenceWatch(silence: silence))
            link.connecting = Task { await self.connectHttp2(to: peer, host: host, link: link, key: key) }
            links[key] = link
            return link
        }
        switch await link.connecting.value {
        case let .failure(failure):
            drop(link, key)
            return .failure(failure)
        case let .success((_, multiplexer)):
            do {
                let stream = try await multiplexer.createStreamChannel { stream in
                    link.watch.opened(stream)
                    return stream.eventLoop.makeCompletedFuture {
                        try stream.pipeline.syncOperations
                            .addHandler(HTTP2FramePayloadToHTTP1ClientCodec(httpProtocol: .https))
                    }
                }.get()
                return .success(stream)
            } catch {
                drop(link, key)
                return .failure(.unreachable)
            }
        }
    }

    /// A TLS connection of its own to the peer's Caddy, over HTTP/1.1, for a WebSocket: Caddy would need extended CONNECT to carry one in an HTTP/2 stream.
    func openTunnel(to peer: Peer, host: String) async -> Result<Channel, RelayFailure> {
        await connect(to: peer, host: host, http2: false) { $0.eventLoop.makeSucceededVoidFuture() }
    }

    private func connectHttp2(
        to peer: Peer, host: String, link: Link, key: String,
    ) async -> Result<(channel: Channel, streams: NIOHTTP2Handler.StreamMultiplexer), RelayFailure> {
        let made = NIOLockedValueBox<(NIOHTTP2Handler.StreamMultiplexer, EventLoopPromise<Void>)?>(nil)
        let opened = await connect(to: peer, host: host, http2: true) { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(link.watch)
                let streams = try channel.pipeline.syncOperations.configureHTTP2Pipeline(
                    mode: .client, connectionConfiguration: http2Connection, streamConfiguration: http2Stream,
                ) { $0.eventLoop.makeSucceededVoidFuture() }
                let settings = channel.eventLoop.makePromise(of: Void.self)
                try channel.pipeline.syncOperations.addHandler(FirstSettings(settings))
                made.withLockedValue { $0 = (streams, settings) }
            }
        }
        let channel: Channel
        switch opened {
        case let .success(opened):
            channel = opened
        case let .failure(failure):
            // The pipeline is built before the handshake, so a failed handshake leaves its promise to fail here.
            made.withLockedValue { $0 }?.1.fail(ChannelError.ioOnClosedChannel)
            return .failure(failure)
        }
        // A Caddy that closes the connection, as it does after 5 idle minutes, leaves the next request to open a new one.
        channel.closeFuture.whenComplete { _ in self.drop(link, key) }
        guard let (streams, settings) = made.withLockedValue({ $0 }) else { return .failure(.unreachable) }
        let limit = channel.eventLoop.scheduleTask(in: .milliseconds(connectMilliseconds)) {
            channel.close(promise: nil)
        }
        defer { limit.cancel() }
        do {
            try await settings.futureResult.get()
            return .success((channel, streams))
        } catch {
            return .failure(.unreachable)
        }
    }

    private func drop(_ link: Link, _ key: String) {
        links.withLockedValue { links in
            if links[key] === link {
                links[key] = nil
            }
        }
    }

    /// A TLS connection to the peer's Caddy for the name the browser asked, checked against this machine's root alone.
    private func connect(
        to peer: Peer, host: String, http2: Bool,
        initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>,
    ) async -> Result<Channel, RelayFailure> {
        guard let rootDer = await readRoot(), let certificate = SecCertificateCreateWithData(nil, rootDer as CFData)
        else { return .failure(.noRoot) }
        let verdict = NIOLockedValueBox<RelayFailure?>(nil)
        let tls = tlsOptions(name: hostname(of: host), root: certificate, verdict: verdict)
        if http2 {
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "h2")
        }
        let address: SocketAddress
        do {
            address = try SocketAddress(ipAddress: peer.ip, port: caddyPort)
        } catch {
            return .failure(.unreachable)
        }
        let connecting = NIOTSConnectionBootstrap(group: group)
            .connectTimeout(.milliseconds(connectMilliseconds))
            // A failed handshake ends the connect at once, where Network.framework would wait for a better network.
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            .tlsOptions(tls)
            .tcpOptions(http2 ? NWProtocolTCP.Options() : keptAliveTcp())
            .channelInitializer(initializer)
            .connect(to: address)
        do {
            return try await .success(connecting.get())
        } catch {
            if let found = verdict.withLockedValue({ $0 }) {
                if case .root = found {
                    root.withLockedValue { $0 = nil }
                }
                return .failure(found)
            }
            if case let NWError.tls(status) = error {
                return .failure(.tls("TLS error \(status)"))
            }
            return .failure(.unreachable)
        }
    }

    /// TLS for the name the browser asked, trusting this machine's root alone; a failed check leaves its reason in verdict.
    private func tlsOptions(
        name: String, root: SecCertificate, verdict: NIOLockedValueBox<RelayFailure?>,
    ) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, name)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trustRef, complete in
            let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, name as CFString))
            SecTrustSetAnchorCertificates(trust, [root] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            var error: CFError?
            let trusted = SecTrustEvaluateWithError(trust, &error)
            if !trusted {
                verdict.withLockedValue { $0 = failure(ofTrust: error) }
            }
            complete(trusted)
        }, DispatchQueue.global())
        return tls
    }

    private func linkKey(_ peer: Peer, _ host: String) -> String {
        "\(peer.ip) \(hostname(of: host))"
    }

    func track(_ exchange: Exchange, ip: String) {
        waiting.withLockedValue { $0[ip, default: [:]][ObjectIdentifier(exchange)] = exchange }
    }

    func settled(_ exchange: Exchange, ip: String) {
        waiting.withLockedValue { $0[ip]?[ObjectIdentifier(exchange)] = nil }
    }

    /// A machine whose devsite node closed its heartbeat connection, as it does before the machine sleeps: a request that waits on it would wait with no limit.
    func gone(_ ips: [String]) {
        let cut = waiting
            .withLockedValue { waiting in ips.flatMap { waiting.removeValue(forKey: $0)?.values ?? [:].values } }
        for exchange in cut {
            exchange.onBrowserLoop { exchange.abort(RelayFailure.gone) }
        }
        // A sleeping machine never closes its side, so a stream on the old connection would wait with no limit; the next request opens a new one.
        let stale = links.withLockedValue { links in
            let stale = links.filter { ips.contains($0.value.ip) }
            for key in stale.keys {
                links[key] = nil
            }
            return Array(stale.values)
        }
        for link in stale {
            Task {
                if case let .success((channel, _)) = await link.connecting.value {
                    channel.close(promise: nil)
                }
            }
        }
    }

    func explain(_ failure: RelayFailure, host: String, peer: Peer) -> String {
        let name = hostname(of: host)
        let address = addressOf(peer.ip, caddyPort)
        switch failure {
        case .noRoot:
            return "devsite: \(name) runs on \(peer.machine), and this machine's devsite node cannot read the CA root "
                + "from Caddy's admin API (GET /pki/ca/local), so it cannot check \(peer.machine)'s certificate.\n"
        case .root:
            return "devsite: \(name) runs on \(peer.machine), whose Caddy serves a certificate "
                + "this machine's CA root does not sign. Run `devsite ca export` on this machine, "
                + "and pipe its output into `devsite init --ca -` on \(peer.machine).\n"
        case let .tls(code):
            return "devsite: \(name) runs on \(peer.machine), and the TLS handshake with its Caddy at \(address) "
                + "failed (\(code)).\n"
        case .gone:
            return "devsite: \(name) runs on \(peer.machine), which went to sleep or stopped its devsite node.\n"
        case .unreachable:
            return "devsite: \(name) runs on \(peer.machine), and its Caddy does not answer at \(address).\n"
        }
    }
}
