// Caddy's one route for every devsite name, `devsite.d/node.caddy`: the LAN guard, then the devsite node, and what Caddy answers while the node does not.
import DevsiteNodeApi
import DevsiteSteps
import Foundation

/// Shorter than the 7-day intermediate, as Caddy's docs require (168h made each leaf end at the same second as its intermediate); 120h still outlasts a weekend with the machine asleep.
private let leafLifetime = "120h"

/// Caddy reads it on every machine: to-main on the pass through the Caddy's own route, passed on the request the main machine gets, which is never passed again.
private let passHeader = "Devsite-Pass"

let nodeRouteFile = "node.caddy"

/// The hosts of the route: every name of both domains.
let nodeRouteHosts = nameSuffixes.map { "*\($0)" }

/// The "node not running" page, from the npm package's assets.
let nodeDownPage = String(bytes: PackageResources.node_down_html, encoding: .utf8) ?? ""

private let heredocEnd = "HTML"

/// The page goes into a Caddyfile heredoc that Caddy fills with placeholders, so a `{` followed by a name (`{env.X}` prints an env var) or a line equal to the heredoc's end must never reach it.
private func heredocLines(_ page: String, indent: String) throws(StopError) -> [String] {
    for (index, line) in page.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        if let brace = line.firstMatch(of: /\{\S/) {
            throw StopError(
                "assets/node-down.html line \(index + 1) holds `\(brace.0)`, which Caddy reads as a placeholder",
            )
        }
        if line.trimmingCharacters(in: .whitespaces) == heredocEnd {
            throw StopError("assets/node-down.html line \(index + 1) is `\(heredocEnd)`, which ends the page early")
        }
    }
    // The page's comments are notes for its editor, not for a visitor.
    var text = page.replacing(/<!--[\s\S]*?-->\n?/, with: "")
    if text.hasSuffix("\n") {
        text.removeLast()
    }
    return text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "\(indent)\($0)" }
}

/// Caddy's one route for every devsite name: the LAN guard, then the node; when the node does not answer, Caddy passes the request to the main machine or answers the "node not running" page itself. page nil answers one line of text, for the JSON printed to a Caddy with no Caddyfile. The page closes the connection: a browser keeps an open one whatever the DNS now says, so a phone would stay on this machine after another one took over (#110). Caddy closes HTTP/1.1 and HTTP/2 on that header but not HTTP/3, so Alt-Svc tells browsers not to use HTTP/3 for these names.
/// A phone keeps the old DNS answer for up to about 20 s, so a machine whose node refused the connection passes the request to the machine Tailscale's DNS names. The pass goes through this Caddy's own route (Devsite-Pass: to-main), because an error inside handle_errors shows no page. A request that may have run is not passed: Caddy itself sends only a safe one (a GET) to the node again, and passes it when that try is refused. A passed answer other than a 502 keeps the connection open, because Chrome loses modules of a page when each answer closes it.
func renderNodeRoute(page: String?) throws(StopError) -> String {
    let head = [
        "# devsite: the route for every devsite name, to the devsite node. init writes this file whole.",
        "\(nodeRouteHosts.joined(separator: ", ")) {",
        "\ttls {",
        "\t\tissuer internal {",
        "\t\t\tlifetime \(leafLifetime)",
        "\t\t}",
        "\t\ton_demand",
        "\t}",
    ]
    let lines = try head + guardLines(matcher: "outside") + toMainLines() + relayedEncodeLines() + toNodeLines()
        + errorLines(down: downLines(page: page)) + ["}", ""]
    return lines.joined(separator: "\n")
}

/// The answer when no node takes the request: the page, or one line of text.
private func downLines(page: String?) throws(StopError) -> [String] {
    guard let page else {
        return [
            "\t\theader {",
            "\t\t\tAlt-Svc clear",
            "\t\t\tConnection close",
            "\t\t}",
            "\t\trespond \"devsite: the devsite node does not answer — run bunx devsite doctor\" 502",
        ]
    }
    return try [
        "\t\theader {",
        "\t\t\tContent-Type \"text/html; charset=utf-8\"",
        "\t\t\tCache-Control no-store",
        "\t\t\tAlt-Svc clear",
        "\t\t\tConnection close",
        "\t\t}",
        "\t\trespond <<\(heredocEnd)",
    ] + heredocLines(page, indent: "\t\t\t") + ["\t\t\t\(heredocEnd) 502"]
}

/// A request another machine passed here goes to the machine Tailscale's DNS names now.
private func toMainLines() -> [String] {
    [
        "\t@to-main header \(passHeader) to-main",
        "\treverse_proxy @to-main {",
        "\t\tdynamic a {",
        // The dot at the end: with no search domains, a DNS server that never replies costs 10 s for each nameserver in /etc/resolv.conf (20 s with Tailscale's two), not a minute.
        "\t\t\tname {host}.",
        "\t\t\tport 443",
        "\t\t\tresolvers 100.100.100.100",
        "\t\t\trefresh 1s",
        "\t\t\tversions ipv4",
        "\t\t}",
        "\t\theader_up Host {host}",
        "\t\theader_up \(passHeader) passed",
        "\t\ttransport http {",
        "\t\t\ttls_server_name {host}",
        "\t\t\tdial_timeout 1500ms",
        "\t\t\ttls_timeout 1500ms",
        "\t\t}",
        "\t}",
    ]
}

/// An answer this Caddy sends to another machine's relay crosses the tailnet, where a page's JavaScript compressed is about 4 times smaller; one a browser on this machine asks for stays as it is, as compressing it costs CPU and saves no time (#271).
private func relayedEncodeLines() -> [String] {
    [
        "\t@relayed header \(relayedHeader) *",
        "\tencode @relayed zstd gzip",
    ]
}

/// Inside reverse_proxy, because Caddy runs a bare header line before the guard. A 101 goes past it, so a WebSocket still opens. The cap keeps Caddy's connections under the node's listen queue (128 on macOS), so a page's module burst gets no reset (#233).
private func toNodeLines() -> [String] {
    [
        "\treverse_proxy 127.0.0.1:\(nodePort) {",
        "\t\ttransport http {",
        "\t\t\tmax_conns_per_host 100",
        "\t\t}",
        "\t\t@answer status 2xx 3xx 4xx 5xx",
        "\t\thandle_response @answer {",
        "\t\t\theader >Alt-Svc clear",
        "\t\t\tcopy_response",
        "\t\t}",
        "\t}",
    ]
}

/// A refused connection to the node passes the request to the main machine through this Caddy's own route; any other error answers `down`.
private func errorLines(down: [String]) -> [String] {
    [
        "\thandle_errors 502 503 504 {",
        "\t\t@pass {",
        "\t\t\thost *.internal",
        "\t\t\tnot header \(passHeader) *",
        "\t\t\tnot header \(relayedHeader) *",
        "\t\t\texpression `{http.error.message}.startsWith(\"dial tcp 127.0.0.1:\(nodePort)\")`",
        "\t\t}",
        "\t\thandle @pass {",
        "\t\t\treverse_proxy 127.0.0.1:443 {",
        "\t\t\t\theader_up Host {host}",
        "\t\t\t\theader_up \(passHeader) to-main",
        "\t\t\t\ttransport http {",
        "\t\t\t\t\ttls_server_name {host}",
        "\t\t\t\t\ttls_insecure_skip_verify",
        "\t\t\t\t}",
        "\t\t\t\t@down status 502",
        "\t\t\t\thandle_response @down {",
        "\t\t\t\t\theader {",
        "\t\t\t\t\t\t>Alt-Svc clear",
        "\t\t\t\t\t\t>Connection close",
        "\t\t\t\t\t}",
        "\t\t\t\t\tcopy_response",
        "\t\t\t\t}",
        "\t\t\t\t@answer status 2xx 3xx 4xx 5xx",
        "\t\t\t\thandle_response @answer {",
        "\t\t\t\t\theader >Alt-Svc clear",
        "\t\t\t\t\tcopy_response",
        "\t\t\t\t}",
        "\t\t\t}",
        "\t\t}",
        "\t\thandle {",
    ] + down.map { $0.isEmpty ? $0 : "\t\($0)" } + [
        "\t\t}",
        "\t}",
    ]
}

/// A file of devsite.d: its name, its text, and what the setup's diff calls a generated file (nil for the guard, which a user's site imports).
struct DevsiteFile {
    let name: String
    let text: String
    let generated: String?
}

/// devsite.d as the setup writes it. page: the "node not running" page.
func devsiteFiles(page: String) throws(StopError) -> [DevsiteFile] {
    try [
        DevsiteFile(name: guardFile, text: renderGuardFile(), generated: nil),
        DevsiteFile(
            name: nodeRouteFile,
            text: renderNodeRoute(page: page),
            generated: "devsite's route to the devsite node",
        ),
    ]
}
