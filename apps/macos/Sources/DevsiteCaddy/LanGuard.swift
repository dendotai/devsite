// The LAN guard (ADR 0002), in one place: the sources it allows, the lines each route starts with, the snippet a site of the user's own imports, and the two questions asked of it: whether a live route has it, and whether it can take the place of a default_bind.
import Darwin

let guardFile = "guard.caddy"

/// Every devsite route starts with the guard: devsite's route to the node, and each site block of the user's own that imports devsite-guard.
let allowedSources = ["127.0.0.1", "::1", "100.64.0.0/10"]

func guardLines(matcher: String) -> [String] {
    ["\t@\(matcher) not remote_ip \(allowedSources.joined(separator: " "))", "\tabort @\(matcher)"]
}

/// The snippet a site block of the user's own imports to take devsite's LAN guard in place of a default_bind. Its matcher name is devsite's, so it cannot clash with one in the user's block.
func renderGuardFile() -> String {
    (["# devsite: `import devsite-guard` in a site block keeps the LAN out of it", "(devsite-guard) {"]
        + guardLines(matcher: "devsite_outside") + ["}", ""]).joined(separator: "\n")
}

/// The sources outside the allowed ones that the guard of a route lets in, or nil when the route starts with no guard. A guard starts the way Caddy's adapter makes devsite's guard lines: a subroute whose first route that can end a request aborts every request from outside the sources it lists. Caddy orders `encode` before `abort`, and an encoding ends no request, so a route that only encodes may come first. A guard that allows fewer sources still keeps the LAN out, so it lets in none.
func sourcesGuardLetsIn(_ route: [String: Any]) -> [String]? {
    func onlyEncodes(_ route: [String: Any]) -> Bool {
        (route["handle"] as? [[String: Any]])?.allSatisfy { $0["handler"] as? String == "encode" } == true
    }
    guard let sub = (route["handle"] as? [[String: Any]])?.first, sub["handler"] as? String == "subroute",
          let first = (sub["routes"] as? [[String: Any]])?.first(where: { !onlyEncodes($0) }),
          let match = first["match"] as? [[String: Any]], match.count == 1,
          let not = match[0]["not"] as? [[String: Any]], not.count == 1,
          let ranges = (not[0]["remote_ip"] as? [String: Any])?["ranges"] as? [String],
          let handle = first["handle"] as? [[String: Any]], handle.count == 1,
          handle[0]["handler"] as? String == "static_response", handle[0]["abort"] as? Bool == true
    else { return nil }
    return ranges.filter { !allowedSources.contains($0) }
}

/// The address's bytes, for IPv4 or IPv6; nil for a name.
private func ipBytes(_ address: String) -> [UInt8]? {
    var ipv4 = in_addr()
    if inet_pton(AF_INET, address, &ipv4) == 1 {
        return withUnsafeBytes(of: &ipv4) { Array($0) }
    }
    var ipv6 = in6_addr()
    if inet_pton(AF_INET6, address, &ipv6) == 1 {
        return withUnsafeBytes(of: &ipv6) { Array($0) }
    }
    return nil
}

/// A bind address the LAN guard also allows: a site that takes the guard in place of the default_bind keeps the same sources.
private func guardAllows(_ bind: String) -> Bool {
    let address = bind.replacing(/^(?:tcp|udp)[46]?\//, with: "")
    if address == "localhost" {
        return true
    }
    guard let bytes = ipBytes(address) else { return false }
    return allowedSources.contains { source in
        let parts = source.split(separator: "/")
        guard let network = ipBytes(String(parts[0])), network.count == bytes.count else { return false }
        let bits = parts.count > 1 ? Int(parts[1]) ?? 0 : bytes.count * 8
        return (0 ..< bits).allSatisfy { bit in
            let mask = UInt8(0x80) >> (bit % 8)
            return bytes[bit / 8] & mask == network[bit / 8] & mask
        }
    }
}

func bindsGuardAllows(_ binds: [String]) -> Bool {
    binds.flatMap { $0.split(whereSeparator: \.isWhitespace).dropFirst().map(String.init) }.allSatisfy(guardAllows)
}
