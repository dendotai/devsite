// How the node finds the Tailscale CLI and reads the other machines from it.
import DevsiteMachine
import DevsiteNodeApi
import DevsitePeers
import Foundation
import Testing

/// Homebrew's `tailscale` is in neither launchd's PATH nor the Tailscale app, which the scratch system root leaves out.
@Test func `with tailscale only in Homebrew's directory, the node lists the other machines`() async throws {
    let root = NSTemporaryDirectory() + "devsite-tailnet-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: root) }
    let bin = "\(root)/opt/homebrew/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let status = """
    {"BackendState":"Running",
     "Self":{"HostName":"here","UserID":1,"OS":"macOS","TailscaleIPs":["100.64.0.1"]},
     "Peer":{"a":{"HostName":"there","UserID":1,"OS":"macOS","TailscaleIPs":["100.64.0.2"],"Online":true}}}
    """
    try TailscaleStandIn.write(status: status, to: "\(bin)/tailscale")

    let tailnet = await MacTailscale(
        env: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "DEVSITE_SYSTEM_ROOT": root],
    ).tailnet()

    #expect(tailnet?.name == "here")
    #expect(tailnet?.machines == [Peer(machine: "there", ip: "100.64.0.2")])
}

@Test func `the node asks only machines of this Tailscale user: it skips a phone and another user's machine`(
) async throws {
    let program = NSTemporaryDirectory() + "devsite-tailscale-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: program) }
    try TailscaleStandIn.write(status: """
    {"BackendState":"Running",
     "Self":{"HostName":"here","UserID":1,"OS":"macOS","TailscaleIPs":["100.64.0.1"]},
     "Peer":{"a":{"HostName":"phone","UserID":1,"OS":"iOS","TailscaleIPs":["100.64.0.2"],"Online":true},
             "b":{"HostName":"shared","UserID":2,"OS":"macOS","TailscaleIPs":["100.64.0.3"],"Online":true},
             "c":{"HostName":"mine","UserID":1,"OS":"macOS","TailscaleIPs":["127.0.0.1"],"Online":true}}}
    """, to: program)
    // It answers as a node does, so the node asks no fallback port, where another test's dev server may listen.
    let mine = try DevServer { _ in .status(.badRequest, [protocolHeader: "2"]) }
    defer { mine.stop() }
    let node = try TestNode(peerPort: mine.port, env: ["DEVSITE_TAILSCALE": program])
    defer { node.stop() }
    #expect(try await node.peers().map(\.machine) == ["mine"])
}

@Test func `the tailnet's name domain is the domain of the split DNS route`() {
    #expect(tailnetSuffix == ".\(splitDnsDomain)")
}
