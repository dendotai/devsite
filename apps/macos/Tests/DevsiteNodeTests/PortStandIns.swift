// Stand-ins for a dev server port the node cannot use: one that is gone, one too busy to take a connection, and one that never answers.
import Darwin
import NIOConcurrencyHelpers
import NIOCore

/// The ports of `onOwnPort`, below the ones the OS gives (49152 up), so no connection of another test takes one once it is free again.
private let ownPorts = 20000 ..< 32000
private let nextPort = NIOLockedValueBox(Int.random(in: ownPorts))

/// Binds to a port of 127.0.0.1 that no other call in this process gets, or to the next one while another program holds it.
func onOwnPort<Bound>(_ bind: (Int) throws -> Bound) throws -> Bound {
    for _ in ownPorts {
        let port = nextPort.withLockedValue { next in
            defer { next = next + 1 < ownPorts.upperBound ? next + 1 : ownPorts.lowerBound }
            return next
        }
        do {
            return try bind(port)
        } catch let error as IOError where error.errnoCode == EADDRINUSE {
            continue
        }
    }
    throw IOError(errnoCode: EADDRINUSE, reason: "bind")
}

/// A socket bound to a port of 127.0.0.1, or to one the OS gives for 0.
private final class BoundSocket {
    let socket: Int32
    let port: Int

    init(port asked: Int, listening: Bool) throws {
        let opened = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = loopback(port: asked)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                Darwin.bind(opened, address, length) == 0 && getsockname(opened, address, &length) == 0
            }
        }
        guard bound, !listening || Darwin.listen(opened, 1) == 0 else {
            let failure = IOError(errnoCode: errno, reason: "bind")
            Darwin.close(opened)
            throw failure
        }
        socket = opened
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    deinit {
        Darwin.close(socket)
    }
}

private func loopback(port: Int) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = UInt16(port).bigEndian
    return address
}

/// The port of a dev server that is gone: nothing holds it, so a connect is refused.
final class ClosedPort {
    let port: Int

    init() throws {
        port = try onOwnPort { try BoundSocket(port: $0, listening: false).port }
    }
}

/// A dev server that never answers a connect: a socket bound with no listen, which macOS drops a connect to, so the connect times out.
final class SilentPort {
    private let socket: BoundSocket
    var port: Int {
        socket.port
    }

    init() throws {
        socket = try BoundSocket(port: 0, listening: false)
    }
}

/// A dev server too busy to take a connection: it listens and never accepts, and its listen queue is full, so macOS resets each new connect, as for Vite during a page's module burst.
final class FullPort {
    private let listener: BoundSocket
    private let queued: [Int32]
    var port: Int {
        listener.port
    }

    init() throws {
        listener = try BoundSocket(port: 0, listening: true)
        var address = loopback(port: listener.port)
        queued = (0 ..< 8).map { _ in
            let client = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
            _ = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            return client
        }
    }

    deinit {
        queued.forEach { Darwin.close($0) }
    }
}
