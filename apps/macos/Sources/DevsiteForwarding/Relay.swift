// The relay (#109): a request for a name live on another machine goes over HTTPS to that machine's Caddy, never to its dev server, which stays on 127.0.0.1 behind the LAN guard (ADR 0002). Every machine serves from one CA root (#104), so this machine's root checks the other machine's certificate. Network.framework makes the TLS connection (ADR 0006).
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import Network
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOHTTP2
import NIOTransportServices
import Security

/// This machine's own Caddy answers in 3–12 ms; the limit only ends the wait on a hung Caddy.
private let adminSeconds = 2.0

/// A machine that sleeps or left the tailnet drops the packets, so a relay whose TLS handshake does not end in this time gives up. The answer has no limit, as a dev server can take long to build a page, while that machine answers (SilenceWatch). The connect, TLS, and the first SETTINGS frame take 3 round trips, about 0.6 s when Tailscale carries the path through a relay server, and a lost SYN adds 1 s (#271).
private let connectMilliseconds: Int64 = 2500

/// Why the check of a certificate failed, for the page the browser gets.
private func failure(ofTrust error: CFError?) -> ForwardFailure {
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
    var connecting: Task<Result<(channel: Channel, streams: NIOHTTP2Handler.StreamMultiplexer), ForwardFailure>, Never>!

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

/// A request to another machine: on a stream of the HTTP/2 connection to that machine's Caddy. A stream carries one request, so it closes after the answer.
struct RelayConnector: Connector {
    let relay: Relay
    let ip: String
    let host: String
    let loop: EventLoop
    let extraHeaders: HTTPHeaders = [relayedHeader: "1"]

    func open(for exchange: Exchange) -> EventLoopFuture<Channel> {
        relay.track(exchange, ip: ip)
        let promise = loop.makePromise(of: Channel.self)
        promise.completeWithTask { [relay, ip, host] in try await relay.openStream(to: ip, host: host).get() }
        return promise.futureResult
    }

    /// A failed stream means the machine does not answer, and a second try would only wait again (#269).
    func openAgain() -> EventLoopFuture<Channel>? {
        nil
    }

    func settled(_ exchange: Exchange) {
        relay.settled(exchange, ip: ip)
    }

    func release(_ connection: Channel) {
        connection.close(promise: nil)
    }
}

final class Relay: Sendable {
    private let env: [String: String]
    /// Each name's connection runs on the next loop, so the pages of two sites do not share a core (#278).
    private let group = NIOTSEventLoopGroup(loopCount: System.coreCount)
    /// The limit holds for the whole call, not for each packet.
    private let adminSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = adminSeconds
        return URLSession(configuration: config)
    }()

    /// Read once and kept until another root signs a certificate, as `init --ca -` can replace this machine's root.
    private let root = NIOLockedValueBox<Data?>(nil)
    /// The HTTP/2 connection to each Caddy, by IP and name, which every request for that name shares until that Caddy closes it.
    private let links = NIOLockedValueBox<[String: Link]>([:])
    /// The exchanges sent to each machine that have no answer yet, by its IP.
    private let waiting = NIOLockedValueBox<[String: [ObjectIdentifier: Exchange]]>([:])

    init(env: [String: String]) {
        self.env = env
    }

    /// Every machine's Caddy listens on 443.
    var caddyPort: Int {
        env.devsite.peerCaddyPort ?? 443
    }

    /// Asks twice: a machine that stalls past the limit misses Caddy's answer, though Caddy is well (#341).
    private func readRoot() async -> Data? {
        if let kept = root.withLockedValue({ $0 }) {
            return kept
        }
        var bytes = await askRoot()
        if bytes == nil {
            bytes = await askRoot()
        }
        guard let bytes else { return nil }
        root.withLockedValue { $0 = bytes }
        return bytes
    }

    private func askRoot() async -> Data? {
        let admin = caddyAdminUrl(env)
        guard let url = URL(string: "\(admin)\(caRootApiPath)") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: adminSeconds)
        // Caddy's admin API answers 403 to a request with an empty origin.
        request.setValue(admin, forHTTPHeaderField: "origin")
        guard let (data, response) = try? await adminSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let pem = caRootPem(inAnswer: data)
        else { return nil }
        return firstCertificateDer(pem)
    }

    /// A stream for one request on the HTTP/2 connection to that machine's Caddy for the name the browser asked, carrying HTTP/1 parts as the exchange writes and reads them. The failure, when it comes, names why.
    func openStream(to ip: String, host: String) async -> Result<Channel, ForwardFailure> {
        let key = linkKey(ip, host)
        let link = links.withLockedValue { links in
            if let link = links[key] {
                return link
            }
            let link = Link(ip: ip, watch: SilenceWatch(silence: .milliseconds(relaySilenceMilliseconds)))
            link.connecting = Task { await self.connectHttp2(to: ip, host: host, link: link, key: key) }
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
                return .failure(.unreachable("no stream opened on the HTTP/2 connection: \(error)"))
            }
        }
    }

    /// A TLS connection of its own to that machine's Caddy, over HTTP/1.1, for a WebSocket: Caddy would need extended CONNECT to carry one in an HTTP/2 stream.
    func openTunnel(to ip: String, host: String) async -> Result<Channel, ForwardFailure> {
        await connect(to: ip, host: host, http2: false) { $0.eventLoop.makeSucceededVoidFuture() }
    }

    private func connectHttp2(
        to ip: String, host: String, link: Link, key: String,
    ) async -> Result<(channel: Channel, streams: NIOHTTP2Handler.StreamMultiplexer), ForwardFailure> {
        let made = NIOLockedValueBox<(NIOHTTP2Handler.StreamMultiplexer, EventLoopPromise<Void>)?>(nil)
        let opened = await connect(to: ip, host: host, http2: true) { channel in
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
        guard let (streams, settings) = made.withLockedValue({ $0 })
        else { return .failure(.unreachable("the HTTP/2 connection was not set up")) }
        let limit = channel.eventLoop.scheduleTask(in: .milliseconds(connectMilliseconds)) {
            channel.close(promise: nil)
        }
        defer { limit.cancel() }
        do {
            try await settings.futureResult.get()
            return .success((channel, streams))
        } catch {
            return .failure(.unreachable("no HTTP/2 settings within \(connectMilliseconds) ms: \(error)"))
        }
    }

    private func drop(_ link: Link, _ key: String) {
        links.withLockedValue { links in
            if links[key] === link {
                links[key] = nil
            }
        }
    }

    /// A TLS connection to that machine's Caddy for the name the browser asked, checked against this machine's root alone.
    private func connect(
        to ip: String, host: String, http2: Bool,
        initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>,
    ) async -> Result<Channel, ForwardFailure> {
        guard let rootDer = await readRoot(), let certificate = SecCertificateCreateWithData(nil, rootDer as CFData)
        else { return .failure(.noRoot) }
        let verdict = NIOLockedValueBox<ForwardFailure?>(nil)
        let tls = tlsOptions(name: hostname(of: host), root: certificate, verdict: verdict)
        if http2 {
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "h2")
        }
        let address: SocketAddress
        do {
            address = try SocketAddress(ipAddress: ip, port: caddyPort)
        } catch {
            return .failure(.unreachable("no address for \(ip):\(caddyPort)"))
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
            return .failure(.unreachable(String(describing: error)))
        }
    }

    /// TLS for the name the browser asked, trusting this machine's root alone; a failed check leaves its reason in verdict.
    private func tlsOptions(
        name: String, root: SecCertificate, verdict: NIOLockedValueBox<ForwardFailure?>,
    ) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, name)
        // A queue of its own: calls that wait for `ps` or `tailscale` can hold every thread of the global queue past the connect limit.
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
        }, DispatchQueue(label: "devsite.relay.certificate-check"))
        return tls
    }

    private func linkKey(_ ip: String, _ host: String) -> String {
        "\(ip) \(hostname(of: host))"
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
            exchange.onBrowserLoop { exchange.abort(.gone) }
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
}
