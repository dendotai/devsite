// The one way a request leaves this node: to a project's dev server, or to the Caddy of the machine where the name is live.
import DevsiteMachine
import DevsiteNodeApi
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// Where a request goes. devServer: a project's dev server on this machine, by its port. machine: the Caddy of another machine, by that machine's name and Tailscale IP.
package enum Upstream: Sendable {
    case devServer(port: Int)
    case machine(name: String, ip: String)
}

package final class Forwarder: Sendable {
    /// The loop that counts each dev server's connections; a browser's connection may run on another.
    let loop: EventLoop
    private let idleTimeout: TimeAmount
    /// The ports of the live projects, and the connections to the dev server on each, made at its first request.
    private let devServers = NIOLockedValueBox<(live: Set<Int>, pools: [Int: DevServerPool])>(([], [:]))
    private let relay: Relay

    package init(loop: EventLoop, env: [String: String]) {
        self.loop = loop
        idleTimeout = env.devsite.devServerIdle
            .map { TimeAmount.milliseconds(Int64(($0 * 1000).rounded())) } ?? devServerIdleTimeout
        relay = Relay(env: env)
    }

    /// Sends the request and streams its answer to the browser. The caller passes the request's later parts to the exchange. The outcome comes on the browser's loop, never before this call returns, and not at all once the browser left. onWritable: the upstream takes bytes again.
    package func forward(
        _ head: HTTPRequestHead, to upstream: Upstream, from context: ChannelHandlerContext,
        onWritable: @escaping () -> Void, onOutcome: @escaping (Exchange.Outcome) -> Void,
    ) -> Exchange {
        let connector: any Connector = switch upstream {
        case let .devServer(port): DevServerConnector(pool: pool(port), loop: context.eventLoop)
        case let .machine(_, ip): RelayConnector(relay: relay, ip: ip, host: host(of: head), loop: context.eventLoop)
        }
        let exchange = Exchange(
            request: head, downstream: context, connector: connector, onWritable: onWritable, onOutcome: onOutcome,
        )
        context.eventLoop.execute { exchange.start() }
        return exchange
    }

    /// Opens a connection of its own for an upgrade request (Vite's HMR WebSocket), and from there on passes bytes both ways untouched. leaveHttp: the caller's HTTP handlers leave the browser's connection; the decoder then hands on the bytes it read past the request.
    package func openTunnel(
        _ head: HTTPRequestHead, to upstream: Upstream, from context: ChannelHandlerContext,
        leaveHttp: @escaping () -> Void, onFailure: @escaping (Error) -> Void,
    ) {
        var request = head
        let opening: EventLoopFuture<Channel>
        switch upstream {
        case let .devServer(port):
            opening = ClientBootstrap(group: context.eventLoop).connectTimeout(devServerConnectTimeout)
                .connect(host: "127.0.0.1", port: port)
        case let .machine(_, ip):
            request.headers.add(name: relayedHeader, value: "1")
            let promise = context.eventLoop.makePromise(of: Channel.self)
            promise.completeWithTask { [relay, name = host(of: head)] in
                try await relay.openTunnel(to: ip, host: name).get()
            }
            opening = promise.futureResult
        }
        let first = requestHead(request)
        opening.assumeIsolated().whenComplete { opened in
            switch opened {
            case let .failure(error):
                onFailure(error)
            case let .success(channel):
                guard context.channel.isActive else { return channel.close(promise: nil) }
                join(context: context, upstream: channel, first: first, leaveHttp: leaveHttp)
            }
        }
    }

    /// The ports of the live projects now: the pool of any other port is retired, and a request to it fails.
    package func setLivePorts(_ ports: Set<Int>) {
        let retired = devServers.withLockedValue { servers in
            servers.live = ports
            let gone = servers.pools.filter { !ports.contains($0.key) }
            for port in gone.keys {
                servers.pools[port] = nil
            }
            return gone.values
        }
        for pool in retired {
            pool.retire()
        }
    }

    /// The pool for the dev server on the port, from any thread.
    func pool(_ port: Int) -> DevServerPool {
        devServers.withLockedValue { servers in
            if let pool = servers.pools[port] {
                return pool
            }
            let pool = DevServerPool(port: port, loop: loop, idleTimeout: idleTimeout)
            // A request that read its project just before the port stopped gets a pool that takes no request.
            guard servers.live.contains(port) else {
                pool.retire()
                return pool
            }
            servers.pools[port] = pool
            return pool
        }
    }

    /// The machines at these Tailscale IPs went to sleep or stopped their node: each request that waits on one ends now.
    package func gone(_ ips: [String]) {
        relay.gone(ips)
    }

    /// As `explain`, on one line for the node's log, with why the connection failed when the page leaves it out.
    package func logText(_ error: Error, host: String, machine: String, ip: String) -> String {
        let text = explain(error, host: host, machine: machine, ip: ip).trimmingCharacters(in: .newlines)
        return ForwardFailure(error).cause.map { "\(text) (\($0))" } ?? text
    }

    /// Why a request for the host got no answer from the machine, for the page the browser gets.
    package func explain(_ error: Error, host: String, machine: String, ip: String) -> String {
        let name = hostname(of: host)
        let address = addressOf(ip, relay.caddyPort)
        switch ForwardFailure(error) {
        case .noRoot:
            return "devsite: \(name) runs on \(machine), and this machine's devsite node cannot read the CA root "
                + "from Caddy's admin API (GET \(caRootApiPath)), so it cannot check \(machine)'s certificate.\n"
        case .root:
            return "devsite: \(name) runs on \(machine), whose Caddy serves a certificate "
                + "this machine's CA root does not sign. Run `devsite ca export` on this machine, "
                + "and pipe its output into `devsite init --ca -` on \(machine).\n"
        case let .tls(code):
            return "devsite: \(name) runs on \(machine), and the TLS handshake with its Caddy at \(address) "
                + "failed (\(code)).\n"
        case .gone:
            return "devsite: \(name) runs on \(machine), which went to sleep or stopped its devsite node.\n"
        case .unreachable:
            return "devsite: \(name) runs on \(machine), and its Caddy does not answer at \(address).\n"
        }
    }
}

private func host(of head: HTTPRequestHead) -> String {
    head.headers.first(name: "host") ?? ""
}
