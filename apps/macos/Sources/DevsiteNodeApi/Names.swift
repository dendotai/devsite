// The name rule: which names a project can have, and the project a host stands for.

// The Host header parsers below run on the event loop for each request of a page's burst, so they compare bytes: a Swift regex literal is parsed again on each call, which took 40% of the loop's time in a burst and left another node's question waiting in the accept queue (#271).

/// The domain of a name any machine of the tailnet opens; it is the domain of the split DNS route (`splitDnsDomain` in DevsiteMachine, which this module may not import).
package let tailnetSuffix = ".internal"

/// The two domains of every devsite name: the tailnet's, and `.localhost` for this machine alone. Caddy's route takes both.
package let nameSuffixes = [tailnetSuffix, ".localhost"]

/// A project's name from a Host header the route sends: `<name>.internal` or `<name>.localhost`, any port.
package func projectName(ofHost host: String?) -> String? {
    guard let host else { return nil }
    let bare = hostname(of: host.lowercased())
    for suffix in nameSuffixes where bare.hasSuffix(suffix) {
        let name = bare.dropLast(suffix.count)
        return isName(name) ? String(name) : nil
    }
    return nil
}

/// A host without its `:<port>`; a colon with no digits after it stays.
package func hostname(of host: String) -> String {
    guard let colon = host.lastIndex(of: ":") else { return host }
    let port = host.utf8[host.utf8.index(after: colon)...]
    return !port.isEmpty && port.allSatisfy(isDigit) ? String(host[..<colon]) : host
}

/// An IP address with its port; an IPv6 address takes brackets.
package func addressOf(_ ip: String, _ port: Int) -> String {
    ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)"
}

/// One DNS label, as names.mjs checks a devSite.name.
package func isName(_ name: some StringProtocol) -> Bool {
    let bytes = Array(name.utf8)
    guard let first = bytes.first, let last = bytes.last, bytes.count <= 63 else { return false }
    return isLetterOrDigit(first) && isLetterOrDigit(last)
        && bytes.allSatisfy { isLetterOrDigit($0) || $0 == UInt8(ascii: "-") }
}

private func isDigit(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
}

private func isLetterOrDigit(_ byte: UInt8) -> Bool {
    isDigit(byte) || (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte | 0x20)
}
