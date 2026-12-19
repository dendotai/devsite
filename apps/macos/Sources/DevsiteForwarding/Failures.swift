// What a connect or a request that failed says about the other side.
import NIOCore
import NIOPosix

/// Why a connect failed. refused: the machine is up, and nothing listens on the port. busy: any other failure, as a full listen queue resets the connect, so it never shows that the program is gone. timedOut: no answer within the limit. noRoute: the machine is out of reach, as one that sleeps or is off.
package enum ConnectFailure: Sendable {
    case refused
    case busy
    case timedOut
    case noRoute

    package init(_ error: Error) {
        // A connect by host name wraps the error of each address it tried.
        if let tried = error as? NIOConnectionError {
            let failures = tried.connectionErrors.map { ConnectFailure($0.error) }
            self = failures.contains(.refused) ? .refused : failures.first ?? .busy
            return
        }
        if case ChannelError.connectTimeout = error {
            self = .timedOut
            return
        }
        self = switch (error as? IOError)?.errnoCode {
        case ECONNREFUSED: .refused
        case ETIMEDOUT: .timedOut
        case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN: .noRoute
        default: .busy
        }
    }
}

/// Why a request got no answer, or a tunnel did not open. unreachable: the upstream took no connection, or closed it before an answer; it holds why. The others come from another machine only. noRoot: the node cannot read this machine's CA root. root: another CA root signed the certificate. tls: the handshake failed for another reason (a name the certificate does not hold, an alert from that Caddy). gone: that machine closed its heartbeat connection while the request waited.
package enum ForwardFailure: Error {
    case unreachable(String)
    case noRoot
    case root
    case tls(String)
    case gone

    package init(_ error: Error) {
        self = error as? ForwardFailure ?? .unreachable(String(describing: error))
    }

    /// Why the connection failed, for the log; the page names the machine and the address only.
    package var cause: String? {
        if case let .unreachable(cause) = self { cause } else { nil }
    }
}
