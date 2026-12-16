// The node's port on 127.0.0.1, taken before any part of the node is built: each part gets the number, and macOS lets a connection wait until the node listens.
import Darwin
import NIOCore

struct LoopbackPort: Sendable {
    let socket: CInt
    let port: Int

    /// 0 takes a port the OS gives.
    init(_ asked: Int) throws {
        let opened = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard opened >= 0 else { throw IOError(errnoCode: errno, reason: "socket") }
        var reuse: CInt = 1
        setsockopt(opened, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<CInt>.size))
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = in_port_t(asked).bigEndian
        let taken = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                Darwin.bind(opened, address, size) == 0 && getsockname(opened, address, &size) == 0
            }
        }
        guard taken else {
            let code = errno
            close(opened)
            throw code == EADDRINUSE
                ? NodeError.portTaken(asked) : IOError(errnoCode: code, reason: "bind 127.0.0.1:\(asked)")
        }
        socket = opened
        port = Int(in_port_t(bigEndian: address.sin_port))
    }
}
