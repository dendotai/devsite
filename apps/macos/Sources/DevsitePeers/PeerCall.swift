// One call from this node to another machine's node, and what its answer, or its failure, says.
import DevsiteForwarding
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// denied: a node on this protocol refused the call (its whois named another user). refused: the machine is reachable and nothing listens on the port (no devsite, or its node stopped). timeout: no reply (the machine sleeps, is off, or its firewall drops the call). notANode: another program on the port: an HTTP answer with no protocol header (http), one that is no HTTP, or a connection it closes.
package enum PeerAnswer: Sendable {
    case answer(Data)
    case otherProtocol(Int?)
    case notANode(http: Bool)
    case refused
    case timeout
    case denied

    /// Nothing, or another program, at the port: the machine's node may listen on a fallback port. A timeout is not one: the machine sleeps or drops the call, and its fallback ports would wait as long.
    package var nodeMayBeElsewhere: Bool {
        switch self {
        case .refused, .notANode: true
        default: false
        }
    }

    /// A node answered: on this protocol or another, or with a refusal of its own.
    var fromNode: Bool {
        switch self {
        case .answer, .otherProtocol, .denied: true
        default: false
        }
    }

    /// nil with no answer, or with one of another shape.
    package func read<Answer: Decodable>(_: Answer.Type) -> Answer? {
        guard case let .answer(data) = self else { return nil }
        return try? JSONDecoder().decode(Answer.self, from: data)
    }
}

private enum CallError: Error {
    case timeout
    case closed
}

/// A whole HTTP answer, read before the call ends. The answer, a close, an error, the time limit, and a failed connect each complete the call's promise; NIO keeps the first and ignores the rest. On the channel's loop.
private final class Collector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    /// The call in flight; nil while the connection waits idle for the next.
    var promise: EventLoopPromise<(HTTPResponseHead, ByteBuffer)>?
    private var head: HTTPResponseHead?
    private var body: ByteBuffer?

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            self.head = head
            body = context.channel.allocator.buffer(capacity: 0)
        case var .body(chunk):
            if (body?.readableBytes ?? 0) + chunk.readableBytes <= maxBody {
                body?.writeBuffer(&chunk)
            }
        case .end:
            if let head, let body {
                promise?.succeed((head, body))
            }
            promise = nil
            head = nil
            body = nil
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        promise?.fail(CallError.closed)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        promise?.fail(error)
        context.close(promise: nil)
    }
}

/// A connection to another node that answered and kept it open, for the next call to the same address: a question over the tailnet then costs no new connect, which a lost SYN delays by a second (#271).
private struct IdleCall {
    let channel: Channel
    let collector: Collector
}

/// The most idle connections kept to one address: a node asks one name at a time, and the takeover vote asks each machine once.
private let idlePerAddress = 4

/// The calls to the other nodes, and the connections they left open.
final class PeerConnections: Sendable {
    private let idle = NIOLockedValueBox<[String: [IdleCall]]>([:])

    /// One HTTP request to another node, with a limit on the whole call, on a connection an earlier call left open, or on a new one. A kept connection the other node closed meanwhile fails at once, and the call goes again on a new connection.
    private func httpCall(
        on loop: EventLoop, to address: SocketAddress, head: HTTPRequestHead, body: Data?, seconds: Double,
    ) async -> Result<(HTTPResponseHead, ByteBuffer), Error> {
        let key = "\(address)"
        while let call = idle.withLockedValue({ $0[key]?.popLast() }) {
            guard call.channel.isActive else { continue }
            let result = await send(head, body: body, on: call, address: address, seconds: seconds)
            if case let .failure(error) = result, error as? CallError == .closed || error is IOError {
                continue
            }
            return result
        }
        let collector = Collector()
        let connected = ClientBootstrap(group: loop)
            .connectTimeout(.milliseconds(Int64(seconds * 1000)))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(collector)
                }
            }
            .connect(to: address)
        do {
            let channel = try await connected.get()
            return await send(head, body: body, on: IdleCall(channel: channel, collector: collector), address: address,
                              seconds: seconds)
        } catch {
            return .failure(error)
        }
    }

    private func send(
        _ head: HTTPRequestHead, body: Data?, on call: IdleCall, address: SocketAddress, seconds: Double,
    ) async -> Result<(HTTPResponseHead, ByteBuffer), Error> {
        let channel = call.channel
        let promise = channel.eventLoop.makePromise(of: (HTTPResponseHead, ByteBuffer).self)
        let limit = channel.eventLoop.scheduleTask(in: .milliseconds(Int64(seconds * 1000))) {
            promise.fail(CallError.timeout)
        }
        channel.eventLoop.execute {
            guard channel.isActive else { return promise.fail(CallError.closed) }
            call.collector.promise = promise
            var sent = head
            sent.headers.replaceOrAdd(name: "host", value: addressOf(address.ipAddress ?? "", address.port ?? 0))
            if let body {
                sent.headers.replaceOrAdd(name: "content-length", value: String(body.count))
            }
            channel.write(HTTPClientRequestPart.head(sent), promise: nil)
            if let body {
                channel.write(HTTPClientRequestPart.body(.byteBuffer(ByteBuffer(bytes: body))), promise: nil)
            }
            channel.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
        }
        defer { limit.cancel() }
        do {
            let answer = try await promise.futureResult.get()
            keepOrClose(call, key: "\(address)", reusable: answer.0.isKeepAlive)
            return .success(answer)
        } catch {
            channel.close(promise: nil)
            return .failure(error)
        }
    }

    private func keepOrClose(_ call: IdleCall, key: String, reusable: Bool) {
        let kept = reusable && idle.withLockedValue { calls in
            guard (calls[key]?.count ?? 0) < idlePerAddress else { return false }
            calls[key, default: []].append(call)
            return true
        }
        if !kept {
            call.channel.close(promise: nil)
        }
    }

    func ask(on loop: EventLoop, ip: String, port: Int, path: String, body: Data?) async -> PeerAnswer {
        guard let address = try? SocketAddress(ipAddress: ip, port: port) else { return .notANode(http: false) }
        let head = HTTPRequestHead(
            version: .http1_1, method: body == nil ? .GET : .POST, uri: path,
            headers: [protocolHeader: String(peerProtocol)],
        )
        let result = await httpCall(on: loop, to: address, head: head, body: body, seconds: peerSeconds)
        switch result {
        case let .success((head, body)):
            guard let theirs = head.headers.first(name: protocolHeader) else { return .notANode(http: true) }
            guard theirs == String(peerProtocol) else { return .otherProtocol(Int(theirs)) }
            guard (200 ..< 300).contains(head.status.code) else { return .denied }
            let data = Data(body.readableBytesView)
            // An answer that is no JSON comes from no node.
            guard (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil else {
                return .notANode(http: false)
            }
            return .answer(data)
        case let .failure(error):
            return peerAnswer(of: error)
        }
    }
}

/// What a call that got no answer says about the peer.
package func peerAnswer(of error: Error) -> PeerAnswer {
    if error as? CallError == .timeout {
        return .timeout
    }
    return switch ConnectFailure(error) {
    case .refused: .refused
    case .timedOut, .noRoute: .timeout
    case .busy: .notANode(http: false)
    }
}

/// A hung node's machine still accepts the connection, while a Tailscale access rule drops it.
package func connects(on loop: EventLoop, ip: String, port: Int, seconds: Double) async -> Bool {
    guard let address = try? SocketAddress(ipAddress: ip, port: port) else { return false }
    let channel = try? await ClientBootstrap(group: loop)
        .connectTimeout(.milliseconds(Int64(seconds * 1000)))
        .connect(to: address).get()
    try? await channel?.close()
    return channel != nil
}
