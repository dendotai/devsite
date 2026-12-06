// The user's own sites in a Caddyfile with a default_bind: Caddy as the user cannot start with a default_bind (ADR 0002), so the setup deletes the line and adds devsite's guard to each site it would open to the LAN, or stops when it cannot.
import Foundation

/// A top-level entry of the user's own that does not import devsite-guard, so a deleted default_bind would open it to the LAN. line: the index of a site block's opening line, where the setup can add the import; nil for an entry it cannot guard: an import of the user's own (the sites it pulls in are not read here) or a site with no braces.
struct UnguardedSite {
    let address: String
    let line: Int?
}

/// A site block being read: its address, its opening line, and whether it imports devsite-guard.
private struct OpenSite {
    let address: String
    let line: Int?
    var guarded = false

    var unguarded: UnguardedSite? {
        guarded ? nil : UnguardedSite(address: address, line: line)
    }
}

/// A line with quoted text and comments dropped, so its braces count.
private func withoutQuotesAndComments(_ raw: Substring) -> String {
    String(raw).replacing(/"(?:[^"\\]|\\.)*"|`[^`]*`/, with: "\"\"").replacing(/(^|\s)#.*$/) { String($0.1) }
}

func unguardedSites(_ text: String) -> [UnguardedSite] {
    var out: [UnguardedSite] = []
    var depth = 0
    // A Caddyfile with one site may leave out the braces: the rest of the file is that site.
    var bracelessSite = false
    var site: OpenSite?
    var globalSeen = false
    for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        let line = withoutQuotesAndComments(raw)
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if depth > 0 || bracelessSite {
            if trimmed.contains(/^import\s+devsite-guard\b/) {
                site?.guarded = true
            }
        } else {
            site.flatMap(\.unguarded).map { out.append($0) }
            site = nil
            if trimmed.isEmpty || hasImportLine(trimmed) {
                continue
            }
            if trimmed == "{", !globalSeen {
                globalSeen = true
            } else if trimmed.contains(/^import\s/) {
                out.append(UnguardedSite(address: trimmed, line: nil))
            } else if trimmed.wholeMatch(of: /\(.+\)\s*\{/) == nil {
                bracelessSite = !trimmed.hasSuffix("{")
                site = OpenSite(address: trimmed.replacing(/\s*\{$/, with: ""), line: bracelessSite ? nil : index)
            }
        }
        if !bracelessSite {
            depth += line.count { $0 == "{" } - line.count { $0 == "}" }
        }
    }
    site.flatMap(\.unguarded).map { out.append($0) }
    return out
}

/// The import goes first in each block, so the guard runs before the site's own handlers.
func addGuardImports(_ text: String, _ sites: [UnguardedSite]) -> String {
    var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    for index in sites.compactMap(\.line).sorted(by: >) {
        lines.insert("\timport devsite-guard", at: index + 1)
    }
    return lines.joined(separator: "\n")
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
