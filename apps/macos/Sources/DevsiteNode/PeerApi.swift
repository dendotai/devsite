// The routes another machine's node calls on this machine's Tailscale IPs: `GET /hello`, `POST /port`, `GET /heartbeats`, `GET /projects/<name>`.
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1

/// Another node's call on a Tailscale IP: only from a device of this machine's Tailscale user, and never a request for a dev server, which other devices reach through Caddy and its LAN guard.
final class PeerHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let core: NodeCore
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    /// An answer is on its way; parts read meanwhile are a pipelined request, which this node does not take.
    private var answering = false
    /// The other node's IPs, once this connection carries heartbeats.
    private var heartbeatIps: [String]?

    init(core: NodeCore) {
        self.core = core
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !answering else { return }
        switch unwrapInboundIn(data) {
        case let .head(head):
            self.head = head
            body.clear()
        case var .body(chunk):
            if body.readableBytes + chunk.readableBytes <= maxBody {
                body.writeBuffer(&chunk)
            }
        case .end:
            guard let head else { return }
            answering = true
            answer(context: context, head: head, body: Data(body.readableBytesView))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if let ips = heartbeatIps {
            let channel = context.channel
            let (mainMachine, relay) = (core.mainMachine, core.relay)
            Task { await mainMachine.removeFollower(channel) }
            relay.gone(ips)
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    private func answer(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
        let from = peerAddress(context.channel.remoteAddress?.ipAddress ?? "")
        let node = core
        let promise = context.eventLoop.makePromise(of: PeerReply.self)
        let steps = SlowAnswerLog()
        promise.completeWithTask {
            steps.mark("start")
            return await node.peerReply(head: head, body: body, from: from, steps: steps)
        }
        promise.futureResult.assumeIsolated().whenSuccess { reply in
            steps.mark("wait to send")
            steps.logIfSlow("the answer to \(from) for \(head.uri)")
            // A caller that left during the lookup gets no answer, and a closed connection never follows.
            guard context.channel.isActive else { return }
            switch reply {
            case let .json(status, text):
                self.send(context: context, head: head, status: status, text: text)
            case let .heartbeats(ips):
                self.heartbeatIps = ips
                self.startHeartbeats(context: context)
            }
        }
    }

    private func send(
        context: ChannelHandlerContext,
        head request: HTTPRequestHead,
        status: HTTPResponseStatus,
        text: String,
    ) {
        var headers: HTTPHeaders = [
            protocolHeader: String(peerProtocol),
            "content-type": "application/json",
            "content-length": String(text.utf8.count),
        ]
        if !request.isKeepAlive {
            headers.add(name: "connection", value: "close")
        }
        context.write(
            wrapOutboundOut(.head(HTTPResponseHead(version: request.version, status: status, headers: headers))),
            promise: nil,
        )
        context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: text)))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        answering = false
        head = nil
        if !request.isKeepAlive {
            context.close(promise: nil)
        }
    }

    private func startHeartbeats(context: ChannelHandlerContext) {
        let headers: HTTPHeaders = [
            protocolHeader: String(peerProtocol),
            "content-type": "text/plain",
            "cache-control": "no-store",
        ]
        context.write(
            wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
            promise: nil,
        )
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: heartbeatLine)))), promise: nil)
        _ = try? context.channel.syncOptions?.setOption(.socketOption(.tcp_nodelay), value: 1)
        let channel = context.channel
        let mainMachine = core.mainMachine
        Task { await mainMachine.addFollower(channel) }
    }
}

private enum PeerReply: Sendable {
    case json(HTTPResponseStatus, String)
    case heartbeats([String])
}

func jsonText(_ value: some Encodable) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return (try? encoder.encode(value)).flatMap { String(bytes: $0, encoding: .utf8) } ?? "null"
}

private func errorReply(_ status: HTTPResponseStatus, _ text: String) -> PeerReply {
    .json(status, jsonText(["error": text]))
}

extension NodeCore {
    fileprivate func peerReply(head: HTTPRequestHead, body: Data, from: String,
                               steps: SlowAnswerLog) async -> PeerReply
    {
        let who = await whois(from, env: env)
        steps.mark("whois")
        guard let net = tailnet, let who, who.user == net.user else {
            return errorReply(.forbidden, "only a device of this machine's Tailscale user")
        }
        guard head.headers.first(name: protocolHeader) == String(peerProtocol) else {
            return errorReply(.badRequest, "this node speaks protocol \(peerProtocol)")
        }
        let (path, _) = splitUri(head.uri)
        let parts = path.split(separator: "/").map(String.init)
        if head.method == .GET, path == "/hello" {
            return await .json(.ok, jsonText(Hello(routeWriter: mainMachine.canWrite())))
        }
        // The port the calling node listens on for other machines; its peer port deletes the saved one.
        if head.method == .POST, path == "/port" {
            let sent = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            guard let port = jsonInt(sent?["port"]), isPort(port), let ip = peerIp(of: who.ips) else {
                return errorReply(.badRequest, "the body needs a port (1-65535)")
            }
            try? await loop.flatSubmit { self.keepPeerPort(ip, port) }.get()
            return .json(.ok, "{}")
        }
        if head.method == .GET, path == "/heartbeats" {
            return .heartbeats(who.ips)
        }
        if head.method == .GET, parts.first == "projects", parts.count == 2 {
            let name = parts[1].lowercased()
            return await .json(.ok, jsonText(PeerProjectAnswer(project: peerProject(name, steps: steps))))
        }
        return errorReply(.notFound, "no \(head.method.rawValue) \(path)")
    }

    private func peerProject(_ name: String, steps: SlowAnswerLog) async -> PeerProject? {
        guard isName(name) else { return nil }
        // A live project whose dev server does not answer is told as not live.
        _ = try? await loop.flatSubmit {
            steps.mark("wait for the loop")
            return self.checkLive(name)
        }.get()
        steps.mark("dev server check")
        return try? await loop.submit { () -> PeerProject? in
            steps.mark("wait to read the project")
            guard let here = self.state.projects[name] else { return nil }
            return PeerProject(
                folder: self.shownFolder(here.folder), live: here.live, project: here.project,
                lastUsed: here.lastUsed,
                startLine: here.startCommand.map { startLine(of: $0, shown: self.shownFolder) },
            )
        }.get()
    }
}

/// The time each step of an answer to another node took, for a log line when the whole answer passes 1 s, as another node waits 1.5 s for it (#269).
final class SlowAnswerLog: Sendable {
    private let started = Date()
    private let marks = NIOLockedValueBox<[(step: String, at: Date)]>([])

    func mark(_ step: String) {
        marks.withLockedValue { $0.append((step, Date())) }
    }

    func logIfSlow(_ what: String) {
        let total = Date().timeIntervalSince(started)
        guard total > 1 else { return }
        let parts = marks.withLockedValue { marks in
            zip([started] + marks.map(\.at), marks).map { from, mark in
                String(format: "%@ %.2f s", mark.step, mark.at.timeIntervalSince(from))
            }
        }
        logError(String(format: "%@ took %.2f s: ", what, total) + parts.joined(separator: ", "))
    }
}

/// An IPv4 caller's address on a dual-stack socket, without its `::ffff:` prefix.
func peerAddress(_ address: String) -> String {
    address.hasPrefix("::ffff:") ? String(address.dropFirst(7)) : address
}
