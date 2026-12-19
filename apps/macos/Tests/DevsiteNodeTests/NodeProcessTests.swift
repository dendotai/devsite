// The node as a process, for what only a process shows: a signal, a taken port, and the start after an update. The node's other tests run it in the process of the tests.
import Foundation
import Testing

/// The built program; `swift test` builds it, as the test target depends on it.
private let devsiteProgram = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(".build/debug/devsite").path

/// `devsite node` on a scratch home, with nothing of this machine's setup in reach.
private final class NodeProgram: NodeClient {
    private let process = Process()
    private let out: String
    private let err: String
    private(set) var port = 0

    /// asked: the port; 0 takes one the OS gives.
    init(_ program: String, home: ScratchHome, port asked: Int) throws {
        let dir = NSTemporaryDirectory() + "devsite-program-\(UUID().uuidString)"
        (out, err) = ("\(dir).out", "\(dir).err")
        let closed = "127.0.0.1:9"
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = ["node", "--port", String(asked)]
        process.environment = [
            "PATH": "/usr/bin:/bin", "DEVSITE_USER_HOME": home.path, "DEVSITE_BREW_PREFIX": "\(home.path)/brew",
            "DEVSITE_TAILSCALE": "/usr/bin/false", "DEVSITE_SECURITY": "/usr/bin/false",
            "DEVSITE_TAILSCALE_API": "http://\(closed)", "DEVSITE_CADDY_ADMIN": "http://\(closed)",
            "DEVSITE_DNSMASQ_AT": closed, "DEVSITE_CADDY_AT": closed,
        ]
        for path in [out, err] {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        process.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: out))
        process.standardError = try FileHandle(forWritingTo: URL(fileURLWithPath: err))
        try process.run()
    }

    deinit {
        process.terminate()
        for path in [out, err] {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// Returns once the node named its port and takes a signal, which it does last.
    func runs() async throws {
        _ = try await eventually(within: 120) {
            let line = try String(contentsOfFile: out, encoding: .utf8)
            port = line.firstMatch(of: /listening on 127\.0\.0\.1:(\d+)\n/).flatMap { Int($0.1) } ?? 0
            return port != 0 || !process.isRunning
        }
        try #require(port != 0, "\(errors())")
        try #require(await eventually(within: 120) { self.ignores(SIGINT) })
    }

    /// Whether the process turned off the signal's own effect, as the node does before it hears the signal.
    private func ignores(_ signal: Int32) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, process.processIdentifier]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return false }
        return info.kp_proc.p_sigignore & (1 << UInt32(signal - 1)) != 0
    }

    /// Sends SIGTERM until the process ended, and returns its exit code. The node hears no signal in the moment between the two steps of its set-up, and ignores a second one.
    func stopped() async throws -> Int32 {
        _ = await eventually(within: 120) {
            process.terminate()
            return !process.isRunning
        }
        return try await exitCode()
    }

    /// The exit code. Never `waitUntilExit`: after an `await` the test can run on another thread than the one that started the program, and the wait then may not end.
    func exitCode() async throws -> Int32 {
        try #require(await eventually(within: 120) { !self.process.isRunning })
        return process.terminationStatus
    }

    func errors() -> String {
        (try? String(contentsOfFile: err, encoding: .utf8)) ?? ""
    }
}

/// A client that many tasks share.
private struct ClientOfPort: NodeClient {
    let port: Int
}

/// The stops answer before they are on disk.
@Test func `a node that gets SIGTERM right after many changes leaves the last of each in its state file`(
) async throws {
    let home = ScratchHome()
    let node = try NodeProgram(devsiteProgram, home: home, port: 0)
    try await node.runs()
    let client = ClientOfPort(port: node.port)
    // All at once, so many changes wait for the disk at the signal.
    try await withThrowingTaskGroup(of: Void.self) { group in
        for port in 1001 ... 1040 {
            group.addTask { try await client.start("web-\(port)", StartBody(port: port)) }
        }
        try await group.waitForAll()
        try await client.start("last", StartBody(port: 1041))
        for port in 1001 ... 1040 {
            group.addTask { try await client.stop("web-\(port)", port: port) }
        }
        try await group.waitForAll()
    }
    #expect(try await node.stopped() == 0)
    let saved = try home.savedProjects()
    #expect(saved.count == 41)
    #expect(saved.filter { $0.value["live"] as? Bool == true }.keys.sorted() == ["last"])
}

@Test func `a second node on a taken port exits 1 with a devsite message`() async throws {
    let first = try TestNode()
    defer { first.stop() }
    let port = first.port
    let node = try NodeProgram(devsiteProgram, home: ScratchHome(), port: port)
    #expect(try await node.exitCode() == 1)
    #expect(node.errors()
        == "devsite node: another process listens on 127.0.0.1:\(port); `lsof -i :\(port)` names it\n")
}

/// The node's own start under launchd after an update (ADR 0008), in a stand-in devsite.app whose launcher records its arguments.
struct TheStartOfANodeInDevsiteApp {
    private let home = ScratchHome()

    private var ran: String {
        "\(home.path)/ran"
    }

    private func startInApp() async throws -> NodeProgram {
        let programs = "\(home.path)/devsite.app/Contents/MacOS"
        try FileManager.default.createDirectory(atPath: programs, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: "\(programs)/devsite", withDestinationPath: devsiteProgram,
        )
        let launcher = "\(programs)/devsite-app"
        try Data("#!/bin/sh\necho \"$@\" >> '\(ran)'\n".utf8).write(to: URL(fileURLWithPath: launcher))
        chmod(launcher, 0o755)
        let node = try NodeProgram("\(programs)/devsite", home: home, port: 0)
        try await node.runs()
        return node
    }

    @Test func `with the update marker, it runs devsite-app after-update`() async throws {
        let support = "\(home.path)/Library/Application Support/devsite"
        try FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(support)/update-installed", contents: nil)
        let node = try await startInApp()
        let file = ran
        #expect(await eventually(within: 120) {
            (try? String(contentsOfFile: file, encoding: .utf8)) == "after-update\n"
        })
        #expect(try await node.stopped() == 0)
    }

    @Test func `with no update marker, it runs no launcher`() async throws {
        let node = try await startInApp()
        // The node takes the signal only after it would have run the launcher.
        #expect(try await node.stopped() == 0)
        #expect(!FileManager.default.fileExists(atPath: ran))
    }
}
