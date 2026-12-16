// One connection of the tailnet in memory (MemoryTailnet).
import NIOConcurrencyHelpers
import NIOCore

/// It sits at the caller's end: it holds the bytes of both directions while one machine is out of reach, and passes them once both are back.
final class Link: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer

    let caller: String
    let target: String
    private weak var net: MemoryTailnet?
    private let waiting = NIOLockedValueBox(false)
    private let channel = NIOLockedValueBox<(any Channel)?>(nil)
    // On the channel's loop.
    private var context: ChannelHandlerContext?
    private var heldIn: [NIOAny] = []
    private var heldOut: [(NIOAny, EventLoopPromise<Void>?)] = []

    var ends: [String] {
        [caller, target]
    }

    /// The caller wrote last, so an answer is due.
    var waits: Bool {
        waiting.withLockedValue { $0 }
    }

    init(caller: String, target: String, net: MemoryTailnet) {
        self.caller = caller
        self.target = target
        self.net = net
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        channel.withLockedValue { $0 = context.channel }
    }

    func handlerRemoved(context _: ChannelHandlerContext) {
        context = nil
        waiting.withLockedValue { $0 = false }
    }

    private var isOpen: Bool {
        net?.joins(ends) ?? true
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard isOpen else { return heldIn.append(data) }
        waiting.withLockedValue { $0 = false }
        context.fireChannelRead(data)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        waiting.withLockedValue { $0 = true }
        guard isOpen else { return heldOut.append((data, promise)) }
        context.write(data, promise: promise)
    }

    func close() {
        channel.withLockedValue { $0 }?.close(promise: nil)
    }

    /// One of the two machines is in reach again, or out of it.
    func changed() {
        channel.withLockedValue { $0 }?.eventLoop.execute {
            guard self.isOpen, let context = self.context else { return }
            let (reads, writes) = (self.heldIn, self.heldOut)
            (self.heldIn, self.heldOut) = ([], [])
            for (data, promise) in writes {
                context.writeAndFlush(data, promise: promise)
            }
            for data in reads {
                self.channelRead(context: context, data: data)
            }
            if !reads.isEmpty {
                context.fireChannelReadComplete()
            }
        }
    }
}
