// How the node finds the Tailscale CLI and reads the other machines from it.
@testable import DevsiteNode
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
    let script = "#!/bin/sh\n[ \"$1 $2\" = 'status --json' ] || exit 1\ncat <<'JSON'\n\(status)\nJSON\n"
    FileManager.default.createFile(atPath: "\(bin)/tailscale", contents: Data(script.utf8))
    chmod("\(bin)/tailscale", 0o755)

    let tailnet = await readTailnet(env: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "DEVSITE_SYSTEM_ROOT": root])

    #expect(tailnet?.name == "here")
    #expect(tailnet?.machines == [Peer(machine: "there", ip: "100.64.0.2")])
}
