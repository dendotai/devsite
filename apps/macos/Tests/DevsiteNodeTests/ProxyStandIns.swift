// A node on a free port of 127.0.0.1 with a scratch home, what a client asks any node, and a stand-in for the Tailscale CLI.
@testable import DevsiteForwarding
@testable import DevsiteNode
import DevsiteProjects
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// A node that listens on 127.0.0.1 alone, and reads its tailnet only when a test asks for it: a name not live here gets the offline page. An idle connection to a dev server stays a minute, so a test the machine slows down never meets the idle limit by chance.
final class TestNode {
    private let home: String
    private let node: Node
    private let channel: Channel
    let port: Int

    convenience init() throws {
        try self.init(idleMilliseconds: 60000)
    }

    convenience init(idleMilliseconds: Int) throws {
        try self.init(peerPort: nil, env: ["DEVSITE_DEV_SERVER_IDLE_MS": String(idleMilliseconds)])
    }

    /// peerPort: the port the node calls the other machines' nodes on.
    init(peerPort: Int?, env: [String: String]) throws {
        home = FileManager.default.temporaryDirectory.appending(path: "devsite-node-\(UUID().uuidString)").path
        // No test reads this machine's tailnet.
        let scratch = ["DEVSITE_TAILSCALE": "/usr/bin/false", "DEVSITE_USER_HOME": home].merging(env) { $1 }
        node = try Node(port: 0, peerPort: peerPort, env: scratch, sources: .thisMac(scratch), makeUpdater: nil)
        channel = try node.listen()
        port = node.port
    }

    var names: LiveNames {
        node.names
    }

    func readTailnet() async {
        await node.tailnet.refresh()
    }

    /// A start of the project's dev server on the port, as the Vite plugin registers it.
    func register(_ name: String, port: Int) throws {
        _ = try node.projects.start(name, DevServerStart(
            project: name, port: port, folder: "/Users/me/\(name)", devsiteVersion: "0.0.0", pid: nil, npmEnv: [:],
        )).wait()
    }

    /// Requests that wait in the node for a connection to the dev server on the port.
    func waiting(port: Int) throws -> Int {
        let forwarder = node.forwarder
        return try forwarder.loop.submit { forwarder.pool(port).waiting.count }.wait()
    }

    func isLive(_ name: String) -> Bool {
        node.projects.livePort(name) != nil
    }

    func savedState() throws -> String {
        try String(contentsOfFile: "\(home)/Library/Application Support/devsite/state.json", encoding: .utf8)
    }

    func stop() {
        channel.close(promise: nil)
        try? FileManager.default.removeItem(atPath: home)
    }
}

/// A stand-in for the Tailscale CLI, whose `status --json` lists this machine and the others, each by its name and IP.
final class TailscaleStandIn {
    private let dir: String
    let program: String

    init(others: [(machine: String, ip: String)]) throws {
        dir = NSTemporaryDirectory() + "devsite-tailscale-\(UUID().uuidString)"
        program = "\(dir)/tailscale"
        let peers = others.enumerated().map { index, other in
            #""\#(index)":{"HostName":"\#(other.machine)","UserID":1,"OS":"macOS","TailscaleIPs":["\#(other.ip)"]}"#
        }
        let status = """
        {"BackendState":"Running",
         "Self":{"HostName":"here","UserID":1,"OS":"macOS","TailscaleIPs":["100.64.0.1"]},
         "Peer":{\(peers.joined(separator: ","))}}
        """
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Self.write(status: status, to: program)
    }

    /// A program that answers `status --json` with the text, and fails on any other call.
    static func write(status: String, to program: String) throws {
        let script = "#!/bin/sh\n[ \"$1 $2\" = 'status --json' ] || exit 1\ncat <<'JSON'\n\(status)\nJSON\n"
        try Data(script.utf8).write(to: URL(fileURLWithPath: program))
        chmod(program, 0o755)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: dir)
    }
}
