// The other machine's Caddy for the relay tests (#109), and the network in front of it.
import CryptoKit
import Foundation
import Network
import NIOConcurrencyHelpers
import NIOCore
import NIOHPACK
import NIOHTTP1
import NIOHTTP2
import NIOPosix
import NIOTLS
import NIOTransportServices
import Security
import Testing

/// A CA root, and a certificate for web.internal that it signs, as each machine's Caddy holds them.
struct TestCa: Sendable {
    /// The root, as Caddy's admin API gives it.
    let root: String
    private let leaf: Data
    /// The leaf's key in the form Security reads.
    private let leafKey: Data

    /// The CA every machine of a tailnet shares (#104), and the CA of a machine that was never joined to it.
    static let shared = Result { try TestCa(name: "SharedRoot") }
    static let other = Result { try TestCa(name: "OtherRoot") }

    private init(name: String) throws {
        let dir = NSTemporaryDirectory() + "devsite-relay-pki-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func openssl(_ line: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = line.split(separator: " ").map(String.init)
            process.currentDirectoryURL = URL(fileURLWithPath: dir)
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "openssl \(line)")
        }
        // Every leaf Caddy issues carries the server-auth key usage, which macOS requires of a TLS server's certificate.
        try Data("subjectAltName=DNS:web.internal\nextendedKeyUsage=serverAuth\n".utf8)
            .write(to: URL(fileURLWithPath: "\(dir)/leaf.ext"))
        // macOS's openssl leaves out the leading zero bytes of a key it makes, and CryptoKit then cannot read it.
        let (rootKey, webKey) = (P256.Signing.PrivateKey(), P256.Signing.PrivateKey())
        for (key, file) in [(rootKey, "root.key"), (webKey, "leaf.key")] {
            try Data(key.pemRepresentation.utf8).write(to: URL(fileURLWithPath: "\(dir)/\(file)"))
        }
        try openssl("req -new -x509 -sha256 -days 2 -subj /CN=\(name) -key root.key -out root.crt")
        try openssl("req -new -subj /CN=web.internal -key leaf.key -out leaf.csr")
        try openssl(
            "x509 -req -sha256 -days 2 -in leaf.csr -CA root.crt -CAkey root.key -CAcreateserial -extfile leaf.ext"
                + " -outform DER -out leaf.der",
        )
        root = try String(contentsOfFile: "\(dir)/root.crt", encoding: .utf8)
        leaf = try Data(contentsOf: URL(fileURLWithPath: "\(dir)/leaf.der"))
        leafKey = webKey.x963Representation
    }

    /// TLS with the leaf, over HTTP/2 or HTTP/1.1, as Caddy offers both. The identity is made in memory, so no Keychain holds it.
    fileprivate func tlsOptions() throws -> NWProtocolTLS.Options {
        let attributes = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ] as CFDictionary
        let key = try #require(SecKeyCreateWithData(leafKey as CFData, attributes, nil))
        let certificate = try #require(SecCertificateCreateWithData(nil, leaf as CFData))
        let identity = try #require(SecIdentityCreate(nil, certificate, key).flatMap { sec_identity_create($0) })
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        for name in ["h2", "http/1.1"] {
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, name)
        }
        return tls
    }
}

/// The other machine's Caddy at 127.0.0.1: it passes each request and each WebSocket to that machine's node with its Host header, as devsite's route does. It takes 10 streams on one connection where Caddy allows 250, so a test's burst passes the limit.
final class CaddyStandIn: Sendable {
    private struct State {
        /// The port of the node behind it; nil answers each request itself.
        var nodePort: Int?
        var connections: [any Channel] = []
    }

    private let state: NIOLockedValueBox<State>
    private let listener: any Channel
    let port: Int

    init(signedBy root: TestCa) async throws {
        let shared = NIOLockedValueBox(State())
        state = shared
        listener = try await NIOTSListenerBootstrap(group: NIOTSEventLoopGroup.singleton)
            .tlsOptions(root.tlsOptions())
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let negotiated = ApplicationProtocolNegotiationHandler { result, channel in
                        shared.withLockedValue { $0.connections.append(channel) }
                        let nodePort = { @Sendable in shared.withLockedValue { $0.nodePort } }
                        return result == .negotiated("h2")
                            ? serveHttp2(on: channel, nodePort: nodePort)
                            : joinBytes(of: channel, to: nodePort() ?? 0)
                    }
                    try channel.pipeline.syncOperations.addHandler(negotiated)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = try #require(listener.localAddress?.port)
    }

    /// The TLS connections it took.
    var connections: Int {
        state.withLockedValue(\.connections.count)
    }

    func serve(nodeAt port: Int) {
        state.withLockedValue { $0.nodePort = port }
    }

    /// From now on it answers each request itself, with no node behind it.
    func answerItself() {
        state.withLockedValue { $0.nodePort = nil }
    }

    /// Closes each connection it holds, as Caddy does after 5 idle minutes.
    func closeConnections() {
        for connection in state.withLockedValue(\.connections) {
            connection.close(promise: nil)
        }
    }

    func stop() {
        listener.close(promise: nil)
        closeConnections()
    }
}

private func serveHttp2(
    on channel: any Channel, nodePort: @escaping @Sendable () -> Int?,
) -> EventLoopFuture<Void> {
    channel.eventLoop.makeCompletedFuture {
        var connection = NIOHTTP2Handler.ConnectionConfiguration()
        connection.initialSettings = [
            HTTP2Setting(parameter: .maxConcurrentStreams, value: 10),
            HTTP2Setting(parameter: .maxHeaderListSize, value: HPACKDecoder.defaultMaxHeaderListSize),
        ]
        _ = try channel.pipeline.syncOperations.configureHTTP2Pipeline(
            mode: .server, connectionConfiguration: connection, streamConfiguration: .init(),
        ) { stream in
            stream.eventLoop.makeCompletedFuture {
                try stream.pipeline.syncOperations.addHandler(HTTP2FramePayloadToHTTP1ServerCodec())
                try stream.pipeline.syncOperations.addHandler(StreamToNode(nodePort: nodePort))
            }
        }
    }
}

/// One request on a stream, sent to the node on a connection of its own, and its answer sent back. An answer the node cuts in the middle ends the stream, as Caddy does.
private final class StreamToNode: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let nodePort: @Sendable () -> Int?
    private var node: (any Channel)?
    /// The parts that came before the connection to the node.
    private var early: [HTTPClientRequestPart] = []
    private var path = ""

    init(nodePort: @escaping @Sendable () -> Int?) {
        self.nodePort = nodePort
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            path = head.uri
            send(.head(HTTPRequestHead(version: .http1_1, method: head.method, uri: head.uri, headers: head.headers)))
            if let port = nodePort() {
                connect(to: port, from: context.channel)
            }
        case let .body(chunk):
            send(.body(.byteBuffer(chunk)))
        case .end:
            guard nodePort() != nil || node != nil else { return answer(context: context) }
            send(.end(nil))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        node?.close(promise: nil)
        context.fireChannelInactive()
    }

    private func send(_ part: HTTPClientRequestPart) {
        if let node {
            node.writeAndFlush(part, promise: nil)
        } else {
            early.append(part)
        }
    }

    private func connect(to port: Int, from stream: any Channel) {
        // The stream's own loop, so no call crosses a loop.
        let handler = NIOLoopBound(self, eventLoop: stream.eventLoop)
        NIOTSConnectionBootstrap(group: stream.eventLoop)
            .channelInitializer { node in
                node.pipeline.addHTTPClientHandlers().flatMap { node.pipeline.addHandler(AnswerToStream(stream)) }
            }
            .connect(host: "127.0.0.1", port: port)
            .hop(to: stream.eventLoop)
            .whenComplete { result in
                guard case let .success(node) = result, stream.isActive else {
                    if case let .success(node) = result {
                        node.close(promise: nil)
                    }
                    return stream.close(promise: nil)
                }
                handler.value.node = node
                for part in handler.value.early {
                    node.writeAndFlush(part, promise: nil)
                }
                handler.value.early = []
            }
    }

    private func answer(context: ChannelHandlerContext) {
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http2, status: .ok))), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: "caddy \(path)")))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}

/// Headers that name one connection: HTTP/2 refuses them in an answer.
private let ofOneConnection = ["connection", "keep-alive", "proxy-connection", "transfer-encoding"]

private final class AnswerToStream: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let stream: any Channel
    private var isWhole = false

    init(_ stream: any Channel) {
        self.stream = stream
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case var .head(head):
            for name in ofOneConnection {
                head.headers.remove(name: name)
            }
            stream.writeAndFlush(HTTPServerResponsePart.head(head), promise: nil)
        case let .body(chunk):
            stream.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(chunk)), promise: nil)
        case .end:
            isWhole = true
            stream.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
            context.close(promise: nil)
        }
    }

    /// A whole answer ends its stream itself, and a close would drop the bytes that still wait for the stream's window.
    func channelInactive(context: ChannelHandlerContext) {
        if !isWhole {
            stream.close(promise: nil)
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: any Error) {
        context.close(promise: nil)
    }
}

// MARK: - Bytes passed on as they are

/// Passes the bytes of one connection to another, and its end.
private final class PassOn: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let target: any Channel
    private let isLost: @Sendable () -> Bool

    init(to target: any Channel, isLost: @escaping @Sendable () -> Bool) {
        self.target = target
        self.isLost = isLost
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        if !isLost() {
            target.writeAndFlush(unwrapInboundIn(data), promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !isLost() {
            target.close(promise: nil)
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: any Error) {
        context.close(promise: nil)
    }
}

private func joinBytes(of channel: any Channel, to port: Int) -> EventLoopFuture<Void> {
    joinBytes(of: channel, to: port) { false }
}

/// Opens a connection to the port of 127.0.0.1, and passes bytes both ways until isLost.
private func joinBytes(
    of near: any Channel, to port: Int, isLost: @escaping @Sendable () -> Bool,
) -> EventLoopFuture<Void> {
    ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .channelInitializer { $0.pipeline.addHandler(PassOn(to: near, isLost: isLost)) }
        .connect(host: "127.0.0.1", port: port)
        .hop(to: near.eventLoop)
        .flatMap { far in near.pipeline.addHandler(PassOn(to: far, isLost: isLost)) }
}

/// The network between the relay and the other machine's Caddy.
final class NetworkStandIn: Sendable {
    private struct State {
        var open: [any Channel] = []
        /// The connections that carry nothing any more.
        var lost: Set<ObjectIdentifier> = []
    }

    private let state: NIOLockedValueBox<State>
    private let listener: any Channel
    let port: Int

    init(to port: Int) async throws {
        let shared = NIOLockedValueBox(State())
        state = shared
        listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { near in
                shared.withLockedValue { $0.open.append(near) }
                let id = ObjectIdentifier(near)
                return joinBytes(of: near, to: port) { shared.withLockedValue { $0.lost.contains(id) } }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        self.port = try #require(listener.localAddress?.port)
    }

    /// Every open connection drops each byte from now on and closes nothing, as when the other machine crashes or loses its network; a connection opened later works, as once the machine is back.
    func loseOpenConnections() {
        state.withLockedValue { state in
            state.lost.formUnion(state.open.map { ObjectIdentifier($0) })
        }
    }

    func stop() {
        listener.close(promise: nil)
        for connection in state.withLockedValue(\.open) {
            connection.close(promise: nil)
        }
    }
}

/// A Caddy that takes each connection and then says nothing.
func silentCaddy() async throws -> any Channel {
    try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .bind(host: "127.0.0.1", port: 0).get()
}
