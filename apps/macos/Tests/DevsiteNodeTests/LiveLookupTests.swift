// The question to the other machines for a name not live here (#267): one at a time for each name, asked once more after a refused or dropped call.
@testable import DevsiteNode
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

/// The other machine's node on a free port of 127.0.0.1: it answers that `web` is live there, after `delay`, and counts the questions. dropFirst: the first questions it drops with no answer.
private final class PeerNode: @unchecked Sendable {
    private let channel: Channel
    let port: Int
    let questions = NIOLockedValueBox(0)
    let connections = NIOLockedValueBox(0)

    init(delay: TimeAmount = .zero, dropFirst: Int = 0) throws {
        let counting = questions
        let accepted = connections
        channel = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                accepted.withLockedValue { $0 += 1 }
                return channel.pipeline.configureHTTPServerPipeline(withErrorHandling: false).flatMap {
                    channel.pipeline.addHandler(PeerAnswers(delay: delay, dropFirst: dropFirst, questions: counting))
                }
            }
            .bind(host: "127.0.0.1", port: 0).wait()
        port = channel.localAddress?.port ?? 0
    }

    deinit {
        channel.close(promise: nil)
    }
}

private final class PeerAnswers: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let delay: TimeAmount
    private let dropFirst: Int
    private let questions: NIOLockedValueBox<Int>

    init(delay: TimeAmount, dropFirst: Int, questions: NIOLockedValueBox<Int>) {
        self.delay = delay
        self.dropFirst = dropFirst
        self.questions = questions
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data) else { return }
        let nth = questions.withLockedValue { $0 += 1; return $0 }
        guard nth > dropFirst else { return context.close(promise: nil) }
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.eventLoop.scheduleTask(in: delay) {
            let later = bound.value
            let body = #"{"project":{"folder":"/Users/me/web","live":true,"project":"web"}}"#
            let headers: HTTPHeaders = [
                protocolHeader: String(peerProtocol), "content-length": String(body.utf8.count),
            ]
            later.write(
                NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
                promise: nil,
            )
            later.write(
                NIOAny(HTTPServerResponsePart.body(.byteBuffer(later.channel.allocator.buffer(string: body)))),
                promise: nil,
            )
            later.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
        }
    }
}

private let other = Peer(machine: "Mac mini", ip: "127.0.0.1")

/// A node whose one other machine is the peer node.
private func nodeWith(_ peer: PeerNode) throws -> TestNode {
    let node = try TestNode()
    node.core.tailnetBox.withLockedValue {
        $0 = Tailnet(ips: ["100.64.0.1"], name: "MacBook Pro", user: 1, machines: [other], peers: [other])
    }
    node.core.caller.peersAt = peer.port
    return node
}

/// One test at a time: a dropped question also goes to the fallback ports, where the other test's peer node may listen.
@Suite(.serialized) struct LiveLookup {
    @Test func `a page's 200 requests at once for a name live on the other machine ask it once`() async throws {
        let peer = try PeerNode(delay: .milliseconds(100))
        let node = try nodeWith(peer)
        defer { node.stop() }
        let core = node.core
        let found = await withTaskGroup(of: Peer?.self) { group in
            for _ in 0 ..< 200 {
                group.addTask { await core.findLive("web").live }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(found.allSatisfy { $0 == other })
        let asked = peer.questions.withLockedValue { $0 }
        #expect(asked == 1)
    }

    @Test func `a question the other machine drops is asked once more`() async throws {
        let peer = try PeerNode(dropFirst: 1)
        let node = try nodeWith(peer)
        defer { node.stop() }
        #expect(await node.core.findLive("web").live == other)
        let asked = peer.questions.withLockedValue { $0 }
        #expect(asked == 2)
    }

    @Test func `a second question to the other machine goes on the connection the first one opened`() async throws {
        let peer = try PeerNode()
        let node = try nodeWith(peer)
        defer { node.stop() }
        #expect(await node.core.findLive("web").live == other)
        node.core.forgetLive("web")
        #expect(await node.core.findLive("web").live == other)
        #expect(peer.questions.withLockedValue { $0 } == 2)
        #expect(peer.connections.withLockedValue { $0 } == 1)
    }
}
