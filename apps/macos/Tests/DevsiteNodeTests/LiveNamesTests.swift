// Where a name is live: the question to the other machines for a name not live here (#267), one at a time for each name, asked once more after a refused or dropped call.
@testable import DevsiteNode
import DevsiteNodeApi
import DevsitePeers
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
private func nodeWith(_ peer: PeerNode) async throws -> TestNode {
    let tailscale = try TailscaleStandIn(others: [(other.machine, other.ip)])
    let node = try TestNode(peerPort: peer.port, env: ["DEVSITE_TAILSCALE": tailscale.program])
    await node.readTailnet()
    withExtendedLifetime(tailscale) {}
    return node
}

/// The machine a request for `web` goes to.
private func machine(of names: LiveNames, relayed: Bool = false) async throws -> Peer? {
    let loop = MultiThreadedEventLoopGroup.singleton.next()
    guard case let .elsewhere(peer) = try await names.find("web", relayed: relayed, on: loop).get() else { return nil }
    return peer
}

/// Runs the questions against a new peer node until each one finds it, and gives the peer node for its counts. On a busy machine an answer can take longer than the node's 2.5 s, and the question then finds nothing.
private func askUntilAnswered(
    _ makePeer: () throws -> PeerNode, _ questions: (PeerNode) async throws -> [Peer?],
) async throws -> PeerNode {
    var peer = try makePeer()
    var found = try await questions(peer)
    for _ in 0 ..< 5 where found.contains(nil) {
        peer = try makePeer()
        found = try await questions(peer)
    }
    #expect(found.allSatisfy { $0 == other })
    return peer
}

/// One test at a time: a dropped question also goes to the fallback ports, where the other test's peer node may listen.
@Suite(.serialized) struct LiveNamesTests {
    @Test func `a page's 200 requests at once for a name live on the other machine ask it once`() async throws {
        let peer = try await askUntilAnswered { try PeerNode(delay: .milliseconds(100)) } _: { peer in
            let node = try await nodeWith(peer)
            defer { node.stop() }
            let names = node.names
            return try await withThrowingTaskGroup(of: Peer?.self) { group in
                for _ in 0 ..< 200 {
                    group.addTask { try await machine(of: names) }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        }
        #expect(peer.questions.withLockedValue { $0 } == 1)
    }

    @Test func `a question the other machine drops is asked once more`() async throws {
        let peer = try await askUntilAnswered { try PeerNode(dropFirst: 1) } _: { peer in
            let node = try await nodeWith(peer)
            defer { node.stop() }
            return try await [machine(of: node.names)]
        }
        #expect(peer.questions.withLockedValue { $0 } == 2)
    }

    @Test func `a second question to the other machine goes on the connection the first one opened`() async throws {
        let peer = try await askUntilAnswered { try PeerNode() } _: { peer in
            let node = try await nodeWith(peer)
            defer { node.stop() }
            let first = try await machine(of: node.names)
            node.names.forgetLive("web")
            return try await [first, machine(of: node.names)]
        }
        #expect(peer.questions.withLockedValue { $0 } == 2)
        #expect(peer.connections.withLockedValue { $0 } == 1)
    }

    @Test func `two nodes in one process each ask on a connection of their own`() async throws {
        let peer = try await askUntilAnswered { try PeerNode() } _: { peer in
            let first = try await nodeWith(peer)
            defer { first.stop() }
            let second = try await nodeWith(peer)
            defer { second.stop() }
            return try await [machine(of: first.names), machine(of: second.names)]
        }
        #expect(peer.questions.withLockedValue { $0 } == 2)
        #expect(peer.connections.withLockedValue { $0 } == 2)
    }

    @Test func `a request another node relayed asks no machine`() async throws {
        let peer = try PeerNode()
        let node = try await nodeWith(peer)
        defer { node.stop() }
        #expect(try await machine(of: node.names, relayed: true) == nil)
        #expect(peer.questions.withLockedValue { $0 } == 0)
    }

    @Test func `a name live here goes to its dev server, and no machine is asked`() async throws {
        let peer = try PeerNode()
        let node = try await nodeWith(peer)
        defer { node.stop() }
        try node.register("web", port: 1001)
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let place = try await node.names.find("web", relayed: false, on: loop).get()
        guard case .here(port: 1001) = place else {
            Issue.record("the name is live here, and the answer is \(place)")
            return
        }
        #expect(peer.questions.withLockedValue { $0 } == 0)
    }
}
