// Whether the other machine still answers while a relayed request waits on it (#277): a machine that crashes or loses its network closes nothing.
import Network
import NIOCore
import NIOHTTP2

/// With nothing read for this long, the relay sends an HTTP/2 PING, and with nothing read for as long again, the machine is gone. Caddy answers a PING itself, whatever the dev server does, so a slow build never counts. The slowest answer measured over the tailnet took 1.56 s, and a lost packet adds 1 s (#271).
let relaySilenceMilliseconds: Int64 = 5000

/// First in the pipeline of the relay's HTTP/2 connection, where it sees every byte. It runs only while a request is open, so an idle connection carries no PING. On the connection's loop.
final class SilenceWatch: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let silence: TimeAmount
    private var context: ChannelHandlerContext?
    private var streams = 0
    private var limit: Scheduled<Void>?
    private var lastRead = NIODeadline.now()

    init(silence: TimeAmount) {
        self.silence = silence
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context _: ChannelHandlerContext) {
        limit?.cancel()
        context = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        lastRead = .now()
        context.fireChannelRead(data)
    }

    func opened(_ stream: Channel) {
        streams += 1
        if streams == 1 {
            lastRead = .now()
            waitForSilence()
        }
        stream.closeFuture.assumeIsolated().whenComplete { _ in
            self.streams -= 1
            if self.streams == 0 {
                self.limit?.cancel()
            }
        }
    }

    private func waitForSilence() {
        schedule(at: lastRead + silence) { context in
            guard self.lastRead + self.silence <= .now() else { return self.waitForSilence() }
            let sent = NIODeadline.now()
            let ping = HTTP2Frame(streamID: .rootStream, payload: .ping(HTTP2PingData(withInteger: 0), ack: false))
            // From the end of the pipeline, so the HTTP/2 handler writes the frame.
            context.channel.writeAndFlush(ping, promise: nil)
            self.schedule(at: sent + self.silence) { context in
                guard self.lastRead < sent else { return self.waitForSilence() }
                context.close(promise: nil)
            }
        }
    }

    private func schedule(at deadline: NIODeadline, _ body: @escaping (ChannelHandlerContext) -> Void) {
        guard let loop = context?.eventLoop else { return }
        limit = loop.assumeIsolated().scheduleTask(deadline: deadline) {
            guard let context = self.context else { return }
            body(context)
        }
    }
}

/// For a WebSocket's own HTTP/1.1 connection, which has no PING: macOS asks the other machine after the same silence, and ends the connection when it gets no answer. The page's HMR client then sees the close, and loads the page again once the machine is back.
func keptAliveTcp() -> NWProtocolTCP.Options {
    let tcp = NWProtocolTCP.Options()
    let seconds = Int(relaySilenceMilliseconds / 1000)
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = seconds
    tcp.keepaliveInterval = 1
    tcp.keepaliveCount = seconds
    // Bytes sent and never acknowledged hold back the keepalive, so they have a limit of their own.
    tcp.connectionDropTime = 2 * seconds
    return tcp
}
