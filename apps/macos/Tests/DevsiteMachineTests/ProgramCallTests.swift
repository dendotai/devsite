// How the node and the setup run a program: where they look for it, what comes back, and the time limit, with scripts in a scratch directory.
import DevsiteMachine
import Foundation
import Testing

private final class Programs {
    let dir = NSTemporaryDirectory() + "devsite-programs-\(UUID().uuidString)"

    deinit {
        try? FileManager.default.removeItem(atPath: dir)
    }

    func add(_ path: String, _ script: String) -> String {
        let file = "\(dir)/\(path)"
        try? FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
        )
        FileManager.default.createFile(atPath: file, contents: Data("#!/bin/sh\n\(script)\n".utf8))
        chmod(file, 0o755)
        return file
    }
}

private let path = ["PATH": "/usr/bin:/bin"]

/// Whether the process whose pid the file holds is gone; launchd collects an ended child a moment later.
private func ended(_ pidFile: String) throws -> Bool {
    let child = try #require(pid_t(readText(pidFile)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""))
    let deadline = Date().addingTimeInterval(10)
    while kill(child, 0) == 0, Date() < deadline {
        usleep(20000)
    }
    return kill(child, 0) == -1
}

@Test func `a program past its time limit is stopped with the programs it started, and reads as failed`() throws {
    let programs = Programs()
    let pidFile = "\(programs.dir)/child"
    // The child holds stdout open, as ruby does below the brew script, and both ignore SIGTERM.
    let slow = programs.add("slow", """
    trap '' TERM
    echo started
    sleep 60 &
    echo $! > '\(pidFile)'
    wait
    sleep 60
    """)
    let start = Date()
    let result = ProgramCall(slow, [], env: path, seconds: 1).runNow()
    #expect(Date().timeIntervalSince(start) < 20)
    #expect(result.status == 1)
    #expect(!result.missing)
    #expect(result.succeeded == nil)
    #expect(try ended(pidFile))
}

@Test func `a child that ignores SIGTERM is stopped too, though the program itself ends on it`() throws {
    let programs = Programs()
    let pidFile = "\(programs.dir)/child"
    let slow = programs.add("slow", """
    (trap '' TERM; exec sleep 60) &
    echo $! > '\(pidFile)'
    wait
    """)
    #expect(ProgramCall(slow, [], env: path, seconds: 1).runNow().status == 1)
    #expect(try ended(pidFile))
}

@Test func `a program that leaves a child on its stdout reads as failed at the limit, and the child is stopped`(
) throws {
    let programs = Programs()
    let pidFile = "\(programs.dir)/child"
    let leaver = programs.add("leaver", "sleep 60 &\necho $! > '\(pidFile)'\necho ok")
    #expect(ProgramCall(leaver, [], env: path, seconds: 1).runNow().status == 1)
    #expect(try ended(pidFile))
}

@Test func `input no program reads does not hold the call past its limit`() {
    var stuck = ProgramCall("sleep", ["60"], env: path, seconds: 1)
    stuck.input = String(repeating: "x", count: 1_000_000)
    let start = Date()
    #expect(stuck.runNow().status == 1)
    #expect(Date().timeIntervalSince(start) < 20)
}

@Test func `a program's answer comes back with its status, whatever its size`() {
    let programs = Programs()
    let big = programs.add("big", "/usr/bin/head -c 1000000 /dev/zero | /usr/bin/tr '\\0' x; exit 3")
    let result = ProgramCall(big, [], env: path, seconds: 30).runNow()
    #expect(result.status == 3)
    #expect(result.out.count == 1_000_000)
    #expect(result.succeeded == nil)
}

@Test func `a program reads its input from stdin, and one that does not read it ends nothing`() {
    var cat = ProgramCall("cat", [], env: path, seconds: 30)
    cat.input = "secret\n"
    #expect(cat.runNow().succeeded == "secret\n")
    var deaf = ProgramCall("true", [], env: path, seconds: 30)
    deaf.input = String(repeating: "x", count: 1_000_000)
    #expect(deaf.runNow().status == 0)
}

@Test func `a bare name is found on PATH first, then in Homebrew's directories`() {
    let programs = Programs()
    let homebrew = programs.add("system/opt/homebrew/bin/tool", "echo homebrew")
    let env = ["PATH": "\(programs.dir)/bin", "DEVSITE_SYSTEM_ROOT": "\(programs.dir)/system"]
    #expect(programPath("tool", env: env) == homebrew)
    let onPath = programs.add("bin/tool", "echo path")
    #expect(programPath("tool", env: env) == onPath)
    #expect(ProgramCall("no-such-tool", [], env: env, seconds: 30).runNow().missing)
}

/// The node runs its programs on the global queue, whose threads can all be taken. The test holds them only until the call ends.
@Test func `a program gets its input while every thread of the global queue is taken`() {
    let release = DispatchSemaphore(value: 0)
    let blocks = 200
    for _ in 0 ..< blocks {
        DispatchQueue.global().async { release.wait() }
    }
    defer {
        for _ in 0 ..< blocks {
            release.signal()
        }
    }
    usleep(200_000)
    var cat = ProgramCall("cat", [], env: path, seconds: 5)
    cat.input = "secret\n"
    #expect(cat.runNow().succeeded == "secret\n")
}
