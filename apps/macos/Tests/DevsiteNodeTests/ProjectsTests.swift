// This machine's projects through the interface of DevsiteProjects: which dev server a name opens, when it is live, and what the state file keeps. The last test alone calls inside the module, as the interface refuses no thread.
import DevsiteForwarding
import DevsiteNodeApi
@testable import DevsiteProjects
import Foundation
import NIOCore
import NIOPosix
import Testing

/// A scratch home. Each `projects()` reads its state file, as a node's start does.
private final class Home {
    private let dir = FileManager.default.temporaryDirectory.appending(path: "devsite-projects-\(UUID().uuidString)")
    private var file: URL {
        dir.appending(path: "Library/Application Support/devsite/state.json")
    }

    deinit {
        try? FileManager.default.removeItem(at: dir)
    }

    func projects() -> Projects {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let env = ["DEVSITE_USER_HOME": dir.path]
        return Projects(loop: loop, env: env, forwarder: Forwarder(loop: loop, env: env))
    }

    func write(_ state: String) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(state.utf8).write(to: file)
    }

    func text() throws -> String {
        try String(contentsOf: file, encoding: .utf8)
    }

    func savedNames() throws -> [String] {
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        return try #require(saved?["projects"] as? [String: Any]).keys.sorted()
    }
}

/// The process of a dev server, which `end` ends with no stop.
private final class DevServerProgram {
    private let process = Process()
    var pid: Int {
        Int(process.processIdentifier)
    }

    init() throws {
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        try process.run()
    }

    deinit {
        process.terminate()
    }

    /// Never `waitUntilExit`: after an `await` the test can run on another thread than the one that started the program, and the wait then may not end.
    func end() async {
        process.terminate()
        #expect(await eventually(within: 20) { !process.isRunning })
    }
}

private func start(port: Int, pid: Int? = nil, folder: String = "/Users/me/web") -> DevServerStart {
    DevServerStart(project: "web", port: port, folder: folder, devsiteVersion: "1.2.3", pid: pid, npmEnv: [:])
}

private func daysAgo(_ days: Int) -> String {
    Date().addingTimeInterval(-Double(days) * 86400).ISO8601Format()
}

private func entry(port: Int, live: Bool, lastUsed: String) -> String {
    #"{"port":\#(port),"folder":"/Users/me/web","live":\#(live),"lastUsed":"\#(lastUsed)"}"#
}

struct TwoDevServersOfOneName {
    private let home = Home()

    @Test func `the name opens the later one, and the answer to its start names the earlier one`() async throws {
        let projects = home.projects()
        let first = try await projects.start("web", start(port: 1001, folder: "/Users/me/first")).get()
        let second = try await projects.start("web", start(port: 1002, folder: "/Users/me/second")).get()
        #expect(first.earlier == nil)
        #expect(second.earlier?.folder == "/Users/me/first")
        #expect(projects.livePort("web") == 1002)
    }

    @Test func `the name goes back to the earlier one when the process of the later one ends`() async throws {
        let projects = home.projects()
        let (first, second) = try (DevServerProgram(), DevServerProgram())
        _ = try await projects.start("web", start(port: 1001, pid: first.pid)).get()
        _ = try await projects.start("web", start(port: 1002, pid: second.pid)).get()
        #expect(projects.livePort("web") == 1002)
        await second.end()
        #expect(await eventually(within: 30) { projects.livePort("web") == 1001 })
        await first.end()
        #expect(await eventually(within: 30) { projects.livePort("web") == nil })
        #expect(projects["web"]?.live == false)
    }

    @Test func `the name goes back to the earlier one when the later one stops after a restart of the node`(
    ) async throws {
        let before = home.projects()
        _ = try await before.start("web", start(port: 1001)).get()
        _ = try await before.start("web", start(port: 1002)).get()
        let after = home.projects()
        try await after.stop("web", port: 1002).get()
        #expect(after.livePort("web") == 1001)
    }

    @Test func `an earlier one that stops leaves the name with the later one, and never gets it back`() async throws {
        let projects = home.projects()
        _ = try await projects.start("web", start(port: 1001)).get()
        _ = try await projects.start("web", start(port: 1002)).get()
        try await projects.stop("web", port: 1001).get()
        #expect(projects.livePort("web") == 1002)
        try await projects.stop("web", port: 1002).get()
        #expect(projects.livePort("web") == nil)
    }
}

struct TheProcessOfADevServer {
    private let home = Home()

    @Test func `one that ended while the node did not run is not live at the next start`() async throws {
        let program = try DevServerProgram()
        _ = try await home.projects().start("web", start(port: 1001, pid: program.pid)).get()
        #expect(home.projects().livePort("web") == 1001)
        await program.end()
        #expect(home.projects().livePort("web") == nil)
    }

    @Test func `a saved pid that macOS gave to another process does not keep the dev server live`() async throws {
        let (program, other) = try (DevServerProgram(), DevServerProgram())
        _ = try await home.projects().start("web", start(port: 1001, pid: program.pid)).get()
        let saved = try home.text()
        let moved = saved.replacingOccurrences(of: #""pid" : \#(program.pid)"#, with: #""pid" : \#(other.pid)"#)
        #expect(moved != saved)
        try home.write(moved)
        #expect(home.projects().livePort("web") == nil)
    }

    @Test func `one process with two names, or on a new port, keeps each name on its newest port`() async throws {
        let projects = home.projects()
        let program = try DevServerProgram()
        _ = try await projects.start("web", start(port: 1001, pid: program.pid)).get()
        let restarted = try await projects.start("web", start(port: 1002, pid: program.pid)).get()
        _ = try await projects.start("api", start(port: 1003, pid: program.pid)).get()
        #expect(restarted.earlier == nil)
        #expect(projects.livePort("web") == 1002)
        #expect(projects.livePort("api") == 1003)
        // The old port went with the restart, so the name does not go back to it.
        try await projects.stop("web", port: 1002).get()
        #expect(projects.livePort("web") == nil)
    }
}

struct ThePortOfADevServer {
    private let home = Home()

    @Test func `a dev server that refuses a connection is not live`() async throws {
        let projects = home.projects()
        let gone = try ClosedPort()
        _ = try await projects.start("web", start(port: gone.port)).get()
        // On a busy machine the check's 300 ms can end before the refusal is read: the dev server then counts as busy, and the next check asks again.
        let deadline = Date().addingTimeInterval(30)
        while try await projects.stillListens("web", port: gone.port).get(), Date() < deadline {}
        #expect(projects.livePort("web") == nil)
    }

    @Test func `a dev server too busy to take a connection is live`() async throws {
        let projects = home.projects()
        let (full, silent) = try (FullPort(), SilentPort())
        defer { withExtendedLifetime((full, silent)) {} }
        for port in [full.port, silent.port] {
            _ = try await projects.start("web", start(port: port)).get()
            #expect(try await projects.stillListens("web", port: port).get())
            try await projects.checkAllLive().get()
            #expect(projects.livePort("web") == port)
        }
    }

    @Test func `a stop for an old port leaves the project live on its new port`() async throws {
        let projects = home.projects()
        _ = try await projects.start("web", start(port: 1002)).get()
        try await projects.stop("web", port: 1001).get()
        #expect(projects.livePort("web") == 1002)
    }

    @Test func `a port the OS gives a second project ends the first one's claim to it`() async throws {
        let projects = home.projects()
        _ = try await projects.start("web", start(port: 1001)).get()
        _ = try await projects.start("api", start(port: 1001)).get()
        #expect(projects.livePort("web") == nil)
        #expect(projects.livePort("api") == 1001)
    }
}

struct TheStateFile {
    private let home = Home()

    /// As devsite 2.0 wrote one: the machine is `mac`, the last start is a day, and no process is named.
    @Test func `one of an older devsite is read`() throws {
        try home.write(#"""
        {"projects":{"web":{"project":"@acme/web","port":1001,"folder":"/Users/me/web","mac":"machine-1",
        "live":true,"lastUsed":"2026-01-31","devsiteVersion":"2.0.0",
        "startCommand":{"cwd":"/Users/me/web","command":"bun dev"}}},
        "fallbackPort":50001,"peerPorts":{"100.64.0.2":50002,"100.64.0.3":0}}
        """#)
        let projects = home.projects()
        #expect(projects["web"] == Project(
            project: "@acme/web", port: 1001, folder: "/Users/me/web", machine: "", live: true,
            lastUsed: "2026-01-31", devsiteVersion: "2.0.0",
            startCommand: StartCommand(cwd: "/Users/me/web", command: "bun dev"),
        ))
        #expect(projects.savedPorts == SavedPorts(fallback: 50001, peers: ["100.64.0.2": 50002]))
    }

    @Test func `the ports for the calls between machines are read again after a restart`() async throws {
        try await home.projects().savePorts { $0 = SavedPorts(fallback: 50001, peers: ["100.64.0.2": 50002]) }.get()
        #expect(home.projects().savedPorts == SavedPorts(fallback: 50001, peers: ["100.64.0.2": 50002]))
    }

    @Test func `an entry the node cannot read leaves the other projects in place`() async throws {
        let web = entry(port: 1001, live: true, lastUsed: daysAgo(1))
        try home.write(#"{"projects":{"web":\#(web),"broken":{"live":false}}}"#)
        let projects = home.projects()
        #expect(projects.livePort("web") == 1001)
        _ = try await projects.start("api", start(port: 1002)).get()
        #expect(try home.savedNames() == ["api", "web"])
    }

    @Test func `a start with no start command drops the one of the earlier start`() async throws {
        try home.write(#"""
        {"projects":{"web":{"port":1001,"folder":"/Users/me/web","lastUsed":"\#(daysAgo(1))",
        "startCommand":{"cwd":"/Users/me/web","command":"bun dev"}}}}
        """#)
        let projects = home.projects()
        #expect(projects["web"]?.startCommand != nil)
        _ = try await projects.start("web", start(port: 1002)).get()
        #expect(projects["web"]?.startCommand == nil)
    }

    @Test func `it holds the last of many changes once they are saved`() async {
        let projects = home.projects()
        for port in 1001 ... 1040 {
            _ = projects.start("web-\(port)", start(port: port))
        }
        for port in 1001 ... 1039 {
            _ = projects.stop("web-\(port)", port: port)
        }
        await projects.saved()
        let again = home.projects().all
        #expect(again.count == 40)
        #expect(again.filter(\.value.live).map(\.key) == ["web-1040"])
    }

    @Test func `a project unused for 90 days leaves it at the node's start, and a live one stays`() async throws {
        let old = entry(port: 1001, live: false, lastUsed: daysAgo(90))
        let recent = entry(port: 1002, live: false, lastUsed: daysAgo(89))
        let running = entry(port: 1003, live: true, lastUsed: daysAgo(200))
        try home.write(#"{"projects":{"old":\#(old),"recent":\#(recent),"running":\#(running)}}"#)
        let projects = home.projects()
        #expect(projects.all.keys.sorted() == ["recent", "running"])
        await projects.saved()
        #expect(try home.savedNames() == ["recent", "running"])
    }

    @Test func `a project that became unused while the node ran leaves it at the next start of any project`(
    ) async throws {
        try home.write(#"{"projects":{"old":\#(entry(port: 1001, live: true, lastUsed: daysAgo(200)))}}"#)
        let projects = home.projects()
        try await projects.stop("old", port: 1001).get()
        #expect(projects["old"]?.live == false)
        _ = try await projects.start("web", start(port: 1002)).get()
        #expect(try home.savedNames() == ["web"])
    }
}

@Test func `a change to the projects from a thread other than their own stops the program`() async {
    await #expect(processExitsWith: .signal(SIGTRAP)) {
        Home().projects().markNotLive("web", port: 1001, because: "the test")
    }
}
