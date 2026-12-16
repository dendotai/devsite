import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

struct HttpStandInRequest {
    var method = ""
    var path = ""
    var authorization: String?
    var body = ""
}

/// An HTTP server on a free port of 127.0.0.1 that answers each path with a fixed status and JSON body, and 404 to any other. answersWhile: a file that must exist for the server to answer; with it missing, the server closes each connection unanswered, as a stopped node. log: a file each request is appended to, as `<method> <path> <body>`.
final class HttpStandIn {
    private let channel: Channel
    let url: String

    convenience init(_ paths: [String: (Int, String)]) throws {
        try self.init(paths, answersWhile: nil, log: nil)
    }

    convenience init(_ paths: [String: (Int, String)], answersWhile: String?, log: String?) throws {
        try self.init(answersWhile: answersWhile, log: log) { _, path, _ in paths[path] ?? (404, "{}") }
    }

    /// An HTTP server whose answer to each request `answer` gives from its method, path, and body, so a stand-in can keep state between requests.
    convenience init(
        answersWhile: String?, log: String?,
        answer answers: @escaping @Sendable (String, String, String) -> (Int, String),
    ) throws {
        try self.init(answersWhile: answersWhile, log: log) { answers($0.method, $0.path, $0.body) }
    }

    init(
        answersWhile: String?, log: String?,
        answerRequest answers: @escaping @Sendable (HttpStandInRequest) -> (Int, String),
    ) throws {
        // NIO's shared group: a group per stand-in whose shutdown each test waits on blocks the test threads when many tests end at once.
        channel = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(HttpStandInAnswer(answers, answersWhile: answersWhile, log: log))
                }
            }
            .bind(host: "127.0.0.1", port: 0).wait()
        url = "http://127.0.0.1:\(channel.localAddress?.port ?? 0)"
    }

    func stop() {
        channel.close(promise: nil)
    }
}

private final class HttpStandInAnswer: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let answers: @Sendable (HttpStandInRequest) -> (Int, String)
    private let answersWhile: String?
    private let log: String?
    private var request = HttpStandInRequest()

    init(
        _ answers: @escaping @Sendable (HttpStandInRequest) -> (Int, String), answersWhile: String?, log: String?,
    ) {
        self.answers = answers
        self.answersWhile = answersWhile
        self.log = log
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            request = HttpStandInRequest(
                method: head.method.rawValue, path: head.uri, authorization: head.headers.first(name: "authorization"),
            )
        case var .body(buffer):
            request.body += buffer.readString(length: buffer.readableBytes) ?? ""
        case .end:
            if let answersWhile, !FileManager.default.fileExists(atPath: answersWhile) {
                context.channel.close(promise: nil)
                return
            }
            if let log {
                let line = Data("\(request.method) \(request.path) \(request.body)\n".utf8)
                if let handle = FileHandle(forWritingAtPath: log) {
                    handle.seekToEndOfFile()
                    handle.write(line)
                    try? handle.close()
                } else {
                    FileManager.default.createFile(atPath: log, contents: line)
                }
            }
            let (status, answer) = answers(request)
            var headers = HTTPHeaders()
            headers.add(name: "content-type", value: "application/json")
            headers.add(name: "content-length", value: String(answer.utf8.count))
            headers.add(name: "connection", value: "close")
            let head = HTTPResponseHead(version: .http1_1, status: .init(statusCode: status), headers: headers)
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            context.write(
                wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(string: answer)))),
                promise: nil,
            )
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
        }
    }
}
