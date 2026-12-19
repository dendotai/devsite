// A browser's (or Caddy's) connections to the node: whole requests and answers, or the raw bytes of one connection.
@testable import DevsitePeers
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

struct Answer {
    let status: Int
    let headers: HTTPHeaders
    let body: String

    func read<Value: Decodable>(_: Value.Type) throws -> Value {
        try JSONDecoder().decode(Value.self, from: Data(body.utf8))
    }
}

struct BrowserRequest {
    var method = HTTPMethod.GET
    var host: String
    var path = "/"
    var headers = HTTPHeaders()
    var body = ""
}

/// One connection of a browser (or of Caddy) to the node: requests one after another, each answer read in full.
final class Browser: @unchecked Sendable {
    let channel: Channel
    private let answers: Answers

    convenience init(nodePort: Int) async throws {
        try await self.init { setUp in
            // As long as an answer may take: a node that listens late takes the connection then, and a busy CI runner can take longer than NIO's 10 s.
            ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).connectTimeout(.seconds(120))
                .channelInitializer(setUp).connect(host: "127.0.0.1", port: nodePort)
        }
    }

    /// opening: makes the connection, and sets it up with the given call.
    init(opening: (@escaping ChannelSetUp) -> EventLoopFuture<any Channel>) async throws {
        let collector = Answers()
        answers = collector
        channel = try await opening { channel in
            channel.pipeline.addHTTPClientHandlers().flatMap { channel.pipeline.addHandler(collector) }
        }.get()
    }

    func get(host: String) async throws -> Answer {
        try await send(BrowserRequest(host: host))
    }

    func request(_ method: HTTPMethod, host: String) async throws -> Answer {
        try await send(BrowserRequest(method: method, host: host))
    }

    func send(_ request: BrowserRequest) async throws -> Answer {
        let future = channel.eventLoop.flatSubmit { [channel, answers] in
            let promise = channel.eventLoop.makePromise(of: Answer.self)
            guard channel.isActive else {
                promise.fail(ChannelError.ioOnClosedChannel)
                return promise.futureResult
            }
            answers.waiting.append(promise)
            var head = HTTPRequestHead(version: .http1_1, method: request.method, uri: request.path)
            head.headers = request.headers
            head.headers.add(name: "host", value: request.host)
            if request.method != .GET {
                head.headers.add(name: "content-length", value: String(request.body.utf8.count))
            }
            channel.write(HTTPClientRequestPart.head(head), promise: nil)
            if !request.body.isEmpty {
                let body = ByteBuffer(string: request.body)
                channel.write(HTTPClientRequestPart.body(.byteBuffer(body)), promise: nil)
            }
            channel.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
            // An answer the node never sends fails the test that waits on it, not the whole run; a busy CI runner answers in under a minute.
            let limit = channel.eventLoop.scheduleTask(in: .seconds(120)) {
                promise.fail(ChannelError.connectTimeout(.seconds(120)))
            }
            promise.futureResult.whenComplete { _ in limit.cancel() }
            return promise.futureResult
        }
        return try await future.get()
    }

    func close() {
        channel.close(promise: nil)
    }
}

private final class Answers: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    /// On the channel's loop.
    var waiting: [EventLoopPromise<Answer>] = []
    private var head: HTTPResponseHead?
    private var body = ByteBuffer()

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            self.head = head
            body.clear()
        case var .body(chunk):
            body.writeBuffer(&chunk)
        case .end:
            if let head, !waiting.isEmpty {
                waiting.removeFirst().succeed(
                    Answer(status: Int(head.status.code), headers: head.headers, body: String(buffer: body)),
                )
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        for promise in waiting {
            promise.fail(ChannelError.ioOnClosedChannel)
        }
        waiting = []
        context.fireChannelInactive()
    }
}

/// One connection to the node as raw bytes, for what a whole answer does not show: an upgrade, two requests at once, an answer that stops in the middle.
final class RawConnection: Sendable {
    private struct Got {
        var text = ""
        var closed = false
    }

    private final class Reader: ChannelInboundHandler, Sendable {
        // swiftlint:disable:next nesting
        typealias InboundIn = ByteBuffer
        let got = NIOLockedValueBox(Got())

        func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
            let chunk = String(buffer: unwrapInboundIn(data))
            got.withLockedValue { $0.text += chunk }
        }

        func channelInactive(context: ChannelHandlerContext) {
            got.withLockedValue { $0.closed = true }
            context.fireChannelInactive()
        }

        func errorCaught(context: ChannelHandlerContext, error _: any Error) {
            context.close(promise: nil)
        }
    }

    private let reader: Reader
    private let channel: any Channel

    convenience init(nodePort: Int) async throws {
        try await self.init { setUp in
            ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).channelInitializer(setUp)
                .connect(host: "127.0.0.1", port: nodePort)
        }
    }

    /// opening: makes the connection, and sets it up with the given call.
    init(opening: (@escaping ChannelSetUp) -> EventLoopFuture<any Channel>) async throws {
        let reads = Reader()
        reader = reads
        channel = try await opening { $0.pipeline.addHandler(reads) }.get()
    }

    /// What came back so far; nil while the request still waits, with no answer and the connection open.
    var answerSoFar: String? {
        reader.got.withLockedValue { $0.text.isEmpty && !$0.closed ? nil : $0.text }
    }

    /// A GET of the path, with no end of the connection after it.
    static func get(_ path: String, host: String, nodePort: Int) async throws -> RawConnection {
        let connection = try await RawConnection(nodePort: nodePort)
        try await connection.send("GET \(path) HTTP/1.1\r\nHost: \(host)\r\n\r\n")
        return connection
    }

    /// An HMR WebSocket's upgrade request, as Caddy forwards it.
    static func upgrade(host: String, nodePort: Int) async throws -> RawConnection {
        let connection = try await RawConnection(nodePort: nodePort)
        let upgrade = "Connection: Upgrade\r\nUpgrade: websocket"
        try await connection.send("GET /hmr HTTP/1.1\r\nHost: \(host)\r\n\(upgrade)\r\n\r\n")
        return connection
    }

    func send(_ text: String) async throws {
        try await channel.writeAndFlush(ByteBuffer(string: text))
    }

    /// The bytes so far, once they hold the text or the connection closed.
    func read(until text: String) async -> String {
        _ = await eventually(within: 120) {
            self.reader.got.withLockedValue { $0.closed || $0.text.contains(text) }
        }
        return reader.got.withLockedValue { $0.text }
    }

    /// Every byte, once the node closed the connection.
    func readToEnd() async -> String {
        #expect(await eventually(within: 120) { self.reader.got.withLockedValue { $0.closed } })
        return reader.got.withLockedValue { $0.text }
    }

    func close() {
        channel.close(promise: nil)
    }
}

/// An HMR WebSocket through the node, open once the 101 arrives.
func openWebSocket(nodePort: Int, host: String) async throws -> RawConnection {
    let socket = try await RawConnection.upgrade(host: host, nodePort: nodePort)
    let got = await socket.read(until: "\r\n\r\n")
    #expect(got.hasPrefix("HTTP/1.1 101"))
    return socket
}
