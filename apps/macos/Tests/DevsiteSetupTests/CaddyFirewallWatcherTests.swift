// devsite's root Caddy firewall watcher (#250, ADR 0009): the script runs under zsh with a scratch Homebrew prefix, a stand-in socketfilterfw that keeps a list in a file and logs each change, and a stand-in notifyutil that prints the notification each time the test asks for one.
@testable import DevsiteDaemons
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

/// --getglobalstate reads FAKE_FW_OFF; --listapps prints the list file as the real one does; each change is applied to the list, then logged.
private let fakeSocketfilterfw = """
#!/bin/zsh -f
case $1 in
  --getglobalstate)
    [[ -e $FAKE_FW_OFF ]] && print 'Firewall is disabled. (State = 0)' || print 'Firewall is enabled. (State = 1)'
    exit 0 ;;
  --listapps)
    i=0
    while IFS=$'\\t' read -r path state; do
      (( ++i )); printf '%s : %s \\n\\t(%s incoming connections)\\n' $i $path $state
    done < $FAKE_FW_LIST
    exit 0 ;;
esac
case $1 in
  --add) printf '%s\\tBlock\\n' $2 >> $FAKE_FW_LIST ;;
  --unblockapp) awk -F '\\t' -v OFS='\\t' -v p=$2 '$1 == p { $2 = "Allow" } 1' $FAKE_FW_LIST > $FAKE_FW_LIST.new ;;
  --remove) awk -F '\\t' -v p=$2 '$1 != p' $FAKE_FW_LIST > $FAKE_FW_LIST.new ;;
esac
case $1 in
  --unblockapp|--remove) mv $FAKE_FW_LIST.new $FAKE_FW_LIST ;;
esac
print -r -- "$*" >> $FAKE_FW_LOG

"""

/// Prints the notification once for each line the test appends to FAKE_POSTS, then exits when FAKE_QUIT exists, as a lost notifyd connection ends it, or once the test process is gone, so a killed run leaves no loop behind.
private let fakeNotifyutil = """
#!/bin/zsh -f
sent=0
while [[ ! -e $FAKE_QUIT ]] && kill -0 $FAKE_TEST_PID 2>/dev/null; do
  posts=$(wc -l < $FAKE_POSTS)
  while (( sent < posts )); do print ai.den.devsite.caddy-firewall; (( ++sent )); done
  sleep 0.02
done

"""

/// One scratch run: the prefix, the stand-ins, and the files the watcher and the stand-ins share.
private final class WatcherRun {
    let dir: String
    let prefix: String
    let watcher: String
    let fwList: String
    let fwLog: String
    let posts: String
    let quit: String
    let fwOff: String
    var process: Process?

    init() {
        dir = (realpath(NSTemporaryDirectory()) ?? NSTemporaryDirectory()) + "/devsite-caddy-fw-\(UUID().uuidString)"
        prefix = "\(dir)/prefix"
        watcher = "\(dir)/root/caddy-firewall.zsh"
        fwList = "\(dir)/fw-list"
        fwLog = "\(dir)/fw-log"
        posts = "\(dir)/posts"
        quit = "\(dir)/quit"
        fwOff = "\(dir)/fw-off"
        write(renderCaddyFirewallWatcher(), to: watcher)
        for (name, body) in [("socketfilterfw", fakeSocketfilterfw), ("notifyutil", fakeNotifyutil)] {
            write(body, to: "\(dir)/\(name)")
            chmod("\(dir)/\(name)", 0o755)
        }
        write("", to: fwList)
        write("", to: fwLog)
        write("", to: posts)
    }

    deinit {
        if let process, process.isRunning {
            process.terminate()
        }
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// Homebrew's Caddy at `version`, with opt/caddy linked to its keg as `brew upgrade` leaves it; the Cellar path.
    @discardableResult
    func install(_ version: String) throws -> String {
        let keg = "\(prefix)/Cellar/caddy/\(version)"
        write("", to: "\(keg)/bin/caddy")
        let opt = "\(prefix)/opt/caddy"
        try? FileManager.default.removeItem(atPath: opt)
        try FileManager.default.createDirectory(atPath: "\(prefix)/opt", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: opt, withDestinationPath: keg)
        return "\(keg)/bin/caddy"
    }

    func list(_ entries: [(String, String)]) {
        write(entries.map { "\($0.0)\t\($0.1)\n" }.joined(), to: fwList)
    }

    func start() throws {
        let started = Process()
        started.executableURL = URL(fileURLWithPath: "/bin/zsh")
        started.arguments = ["-f", watcher, prefix, "\(dir)/socketfilterfw"]
        started.environment = [
            "PATH": "/usr/bin:/bin", "DEVSITE_NOTIFYUTIL": "\(dir)/notifyutil", "FAKE_FW_LIST": fwList,
            "FAKE_FW_LOG": fwLog, "FAKE_POSTS": posts, "FAKE_QUIT": quit, "FAKE_FW_OFF": fwOff,
            "FAKE_TEST_PID": String(getpid()),
        ]
        started.standardOutput = FileHandle.nullDevice
        started.standardError = FileHandle.nullDevice
        try started.run()
        process = started
    }

    func post() {
        appendLine("post", to: posts)
    }

    var changes: [String] {
        lines(fwLog)
    }

    var added: [String] {
        lines("\(dir)/root/caddy-firewall-added")
    }

    /// Waits until the log holds `count` changes; a busy machine runs the scripts slowly.
    func waitForChanges(_ count: Int) async throws {
        let deadline = Date().addingTimeInterval(20)
        while changes.count < count, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Ends notifyutil, so the watcher exits 1, and returns its exit code.
    func end() async throws -> Int32? {
        write("", to: quit)
        return try await exitCode()
    }

    /// The watcher's exit code once it ends, or nil after 20 s. Never `waitUntilExit`: in an async test it can run on another thread than the start did, and then waits with no end for a program that is gone.
    func exitCode() async throws -> Int32? {
        let deadline = Date().addingTimeInterval(20)
        while process?.isRunning == true, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let process, !process.isRunning else { return nil }
        return process.terminationStatus
    }
}

private func lines(_ path: String) -> [String] {
    (readText(path) ?? "").split(separator: "\n").map(String.init)
}

@Test func `at its start the watcher adds and allows Homebrew's Caddy, and removes a Caddy Cellar path that is gone`(
) async throws {
    let run = WatcherRun()
    let real = try run.install("2.11.9")
    let gone = "\(run.prefix)/Cellar/caddy/2.11.2/bin/caddy"
    let other = "/Applications/Other.app"
    run.list([(gone, "Allow"), (other, "Allow")])
    try run.start()
    try await run.waitForChanges(3)
    #expect(run.changes == ["--remove \(gone)", "--add \(real)", "--unblockapp \(real)"])
    #expect(run.added == [real])
    #expect(readText(run.fwList) == "\(other)\tAllow\n\(real)\tAllow\n")
    #expect(try await run.end() == 1)
}

@Test func `a notification after an upgrade allows the new Cellar path and removes the one the upgrade deleted`(
) async throws {
    let run = WatcherRun()
    let old = try run.install("2.11.2")
    try run.start()
    try await run.waitForChanges(2)
    try FileManager.default.removeItem(atPath: "\(run.prefix)/Cellar/caddy/2.11.2")
    let real = try run.install("2.11.9")
    run.post()
    try await run.waitForChanges(5)
    #expect(run.changes == [
        "--add \(old)", "--unblockapp \(old)", "--remove \(old)", "--add \(real)", "--unblockapp \(real)",
    ])
    #expect(run.added == [old, real])
    #expect(readText(run.fwList) == "\(real)\tAllow\n")
    #expect(try await run.end() == 1)
}

@Test func `a Caddy the firewall already allows: the watcher only unblocks it again`() async throws {
    let run = WatcherRun()
    let real = try run.install("2.11.9")
    run.list([(real, "Allow")])
    try run.start()
    try await run.waitForChanges(1)
    #expect(run.changes == ["--unblockapp \(real)"])
    #expect(run.added.isEmpty)
    #expect(try await run.end() == 1)
}

@Test func `with the firewall off the watcher changes nothing`() async throws {
    let run = WatcherRun()
    try run.install("2.11.9")
    write("", to: run.fwOff)
    try run.start()
    run.post()
    try await Task.sleep(for: .milliseconds(500))
    #expect(try await run.end() == 1)
    #expect(run.changes.isEmpty)
}

@Test func `an opt link that points outside Homebrew's Caddy Cellar: the watcher allows nothing`() async throws {
    let run = WatcherRun()
    let elsewhere = "\(run.dir)/elsewhere/bin/caddy"
    write("", to: elsewhere)
    try FileManager.default.createDirectory(atPath: "\(run.prefix)/opt", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: "\(run.prefix)/opt/caddy", withDestinationPath: "\(run.dir)/elsewhere",
    )
    try run.start()
    try await Task.sleep(for: .milliseconds(500))
    #expect(try await run.end() == 1)
    #expect(run.changes.isEmpty)
}

@Test func `a SIGTERM, as launchd sends on bootout, exits 0`() async throws {
    let run = WatcherRun()
    let real = try run.install("2.11.9")
    run.list([(real, "Allow")])
    try run.start()
    try await run.waitForChanges(1)
    try #require(run.process).terminate()
    #expect(try await run.exitCode() == 0)
}
