/// Caddy's one route proxies to this port, so it is fixed: the OS never assigns a port below 49152 on macOS.
package let nodePort = 47380

/// A node whose peer port another program holds on its Tailscale IP listens on the first free port of these instead, so every node can find it with no lookup service; with these taken too, on a port the OS gives, which it tells the other nodes (#127).
package func fallbackPorts(_ peerPort: Int) -> ClosedRange<Int> {
    peerPort + 1 ... peerPort + 4
}

package func isPort(_ number: Int) -> Bool {
    (1 ... 65535).contains(number)
}

/// How often the node reads its Tailscale IPs again and retries a taken port, as Tailscale can start after the node or get a new IP.
package let tailnetRefreshMilliseconds = 10000
