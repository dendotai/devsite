// `devsite doctor`'s HTTPS request to a running project's `.internal` name over this machine's Tailscale IP (#250): the firewall lets loopback through, so only a request to the Tailscale IP shows a Caddy that other machines cannot reach.
import Foundation
import Testing

private let label = "other machines reach web.internal on this machine's Tailscale IP"

/// A set-up machine with Tailscale up, whose node lists web, running when `live`. curl: the body of the stand-in curl script.
private func runningMachine(live: Bool, curl: String) throws -> Machine {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(projects: ["web": live ? ["live": "true"] : [:]])
    machine.tailnet(DnsNet())
    machine.fake("curl", curl)
    return machine
}

@Test func `a running project that answers over the Tailscale IP: green, with its HTTP status`() throws {
    let machine = try runningMachine(live: true, curl: "printf 200")
    let result = machine.run()
    #expect(result.stdout.contains("✓ \(label) — HTTP 200 from https://web.internal on \(tailscaleIp)"))
    #expect(result.calls.contains { $0.hasSuffix("--resolve web.internal:443:\(tailscaleIp) https://web.internal/") })
}

@Test func `any HTTP status counts as an answer`() throws {
    let machine = try runningMachine(live: true, curl: "printf 502")
    let result = machine.run()
    #expect(result.stdout.contains("✓ \(label) — HTTP 502 from https://web.internal on \(tailscaleIp)"))
}

@Test func `a connection that closes during the TLS handshake: doctor is red`() throws {
    let machine = try runningMachine(live: true, curl: "printf 000; exit 35")
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ \(label) — the connection to \(tailscaleIp):443 closed during the TLS handshake",
    ))
    #expect(result.status == 1)
}

@Test func `a refused connection names it`() throws {
    let machine = try runningMachine(live: true, curl: "printf 000; exit 7")
    let result = machine.run()
    #expect(result.stdout.contains("✗ \(label) — nothing accepts connections on \(tailscaleIp):443"))
}

@Test func `no running project: the request is skipped`() throws {
    let machine = try runningMachine(live: false, curl: "exit 99")
    let result = machine.run()
    #expect(result.stdout
        .contains("– other machines reach a project's .internal name — no project runs on this machine"))
    #expect(!result.programs.contains("curl"))
}

@Test func `a Tailscale that is down: the request is skipped`() throws {
    let machine = try runningMachine(live: true, curl: "exit 99")
    machine.tailnet(DnsNet(backend: "Stopped"))
    let result = machine.run()
    #expect(result.stdout.contains("– \(label) — Tailscale is switched off"))
    #expect(!result.programs.contains("curl"))
}

@Test func `an HTTP status counts even when curl fails after it`() throws {
    let machine = try runningMachine(live: true, curl: "printf 200; exit 28")
    let result = machine.run()
    #expect(result.stdout.contains("✓ \(label) — HTTP 200 from https://web.internal on \(tailscaleIp)"))
}

@Test func `a node that does not answer: the request is skipped with that reason`() {
    let machine = Machine()
    machine.tailnet(DnsNet())
    machine.fake("curl", "exit 99")
    let result = machine.run()
    #expect(result.stdout.contains(
        "– other machines reach a project's .internal name — the devsite node does not answer",
    ))
    #expect(!result.programs.contains("curl"))
}

@Test func `a Caddy whose admin API does not answer: the request is skipped`() throws {
    let machine = Machine()
    try machine.nodeAnswers(projects: ["web": ["live": "true"]])
    machine.tailnet(DnsNet())
    machine.fake("curl", "exit 99")
    let result = machine.run()
    #expect(result.stdout.contains("– \(label) — Caddy's admin API does not answer"))
    #expect(!result.programs.contains("curl"))
}
