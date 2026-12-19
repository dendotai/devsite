// devsite's root dnsmasq watcher (#75): the script runs under zsh with a stand-in scutil that plays a scripted notification sequence, a stand-in ifconfig that shows the machine's addresses at that moment, a stand-in dnsmasq that logs each start and stop, and a stand-in socketfilterfw that lists FAKE_FW_LIST and logs each change. Each test reads that log and the watcher's exit code.
@testable import DevsiteDaemons
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

/// The watcher's own default: far longer than the pauses inside a burst, even on a busy CI runner.
private let settle = "0.5"
private let tailnetLine = "\tinet 100.90.1.2 --> 100.90.1.2 netmask 0xffffffff"
private let lanLine = "\tinet 192.168.1.5 netmask 0xffffff00 broadcast 192.168.1.255"
/// In 100.0.0.0/8 but outside Tailscale's 100.64.0.0/10.
private let other100Line = "\tinet 100.20.1.2 netmask 0xffffff00"

/// Before the steps, scutil waits for the watcher's first look. up, down, other: the machine's addresses from then on; event: a notification; restart: the line notifyutil prints for the node's notification after a `brew upgrade`, on the same pipe; a number: a pause in seconds; settled: scutil waits until the watcher has looked at the addresses after the burst, since a time a loaded machine can miss. After the steps it logs "end" and exits, as a lost scutil would. The watcher starts dnsmasq in the background, so nothing else orders dnsmasq's lines before "end": scutil first waits until the log holds FAKE_LINES_BEFORE_END lines, and touches FAKE_LATE when they do not come within 30 s, as long as a loaded full run can stall a test. FAKE_HOLD keeps it up, as the real one stays, until the watcher stops it; a full test run can hold up this test's next look for over 30 s, and a scutil that ended by then sends the watcher down its exit 1 path.
private let fakeScutil = """
#!/bin/zsh -f
looked() {
  local n=$1
  while (( $(wc -l < $FAKE_LOOKS) < n )); do kill -0 $FAKE_TEST_PID 2>/dev/null || exit 1; sleep 0.01; done
  sleep 0.1
}
looks=1
looked $looks
for step in "${(@f)$(<$FAKE_STEPS)}"; do
  case $step in
    up) print -r -- $'\(tailnetLine.replacingOccurrences(of: "\t", with: "\\t"))' > $FAKE_ADDRESSES ;;
    down) print -r -- $'\(lanLine.replacingOccurrences(of: "\t", with: "\\t"))' > $FAKE_ADDRESSES ;;
    other) print -r -- $'\(other100Line.replacingOccurrences(of: "\t", with: "\\t"))' > $FAKE_ADDRESSES ;;
    event) print '  changed key [0] = State:/Network/Interface/utun4/IPv4' ;;
    restart) print ai.den.devsite.dnsmasq ;;
    settled) looked $(( ++looks )) ;;
    *) sleep $step ;;
  esac
done
zmodload zsh/datetime
late=$(( EPOCHREALTIME + 30 ))
while (( $(wc -l < $FAKE_LOG) < FAKE_LINES_BEFORE_END )); do
  (( EPOCHREALTIME > late )) && { : > $FAKE_LATE; break }
  sleep 0.01
done
print end >> $FAKE_LOG
[[ -n $FAKE_HOLD ]] && exec sleep 600

"""

private let fakeIfconfig = """
#!/bin/zsh -f
print >> $FAKE_LOOKS
print -r -- $'\\tinet 127.0.0.1 netmask 0xff000000'
cat $FAKE_ADDRESSES

"""

/// notifyutil stays registered until the watcher stops it; the scripted restart line comes from the stand-in scutil.
private let fakeNotifyutil = """
#!/bin/zsh -f
exec sleep 600

"""

/// FAKE_EXITS: dnsmasq stops at once, as it does when its config names an absent listen address. zsh runs the trap at once while it waits on a builtin wait, not on a foreground sleep. The sleep outlasts a full test run's stall: a stand-in that ended on its own logs no "stop".
private let fakeDnsmasq = """
#!/bin/zsh -f
print "start $*" >> $FAKE_LOG
[[ -n $FAKE_EXITS ]] && { print exited >> $FAKE_LOG; exit 2 }
trap 'print stop >> $FAKE_LOG; kill $!; exit 0' TERM
sleep 600 & wait $!

"""

/// --listapps prints FAKE_FW_LIST; every other call is a change, logged to FAKE_FW_LOG.
private let fakeSocketfilterfw = """
#!/bin/zsh -f
[[ $1 == --listapps ]] && { cat $FAKE_FW_LIST; exit 0 }
print -r -- "$*" >> $FAKE_FW_LOG

"""

/// One set of scripts for every test.
private struct Scripts {
    let bin: String
    let dnsmasq: String
    let socketfilterfw: String
    let notifyutil: String
    let watcher: String

    static let shared = make()

    private static func make() -> Scripts {
        let dir = NSTemporaryDirectory() + "devsite-watcher-\(UUID().uuidString)"
        func script(_ path: String, _ body: String) -> String {
            write(body, to: path)
            chmod(path, 0o755)
            return path
        }
        _ = script("\(dir)/bin/scutil", fakeScutil)
        let ifconfig = script("\(dir)/bin/ifconfig", fakeIfconfig)
        let fakeDnsmasqPath = script("\(dir)/dnsmasq", fakeDnsmasq)
        let fakeSocketfilterfwPath = script("\(dir)/socketfilterfw", fakeSocketfilterfw)
        // Each runs once here: macOS checks a script on its first run, which can take longer than a settle time.
        for program in [ifconfig, fakeDnsmasqPath, fakeSocketfilterfwPath] {
            let warmUp = Process()
            warmUp.executableURL = URL(fileURLWithPath: program)
            warmUp.environment = [
                "FAKE_LOG": "/dev/null", "FAKE_LOOKS": "/dev/null", "FAKE_ADDRESSES": "/dev/null", "FAKE_EXITS": "1",
                "FAKE_FW_LIST": "/dev/null", "FAKE_FW_LOG": "/dev/null",
            ]
            warmUp.standardOutput = FileHandle.nullDevice
            try? warmUp.run()
            warmUp.waitUntilExit()
        }
        return Scripts(
            bin: "\(dir)/bin", dnsmasq: fakeDnsmasqPath, socketfilterfw: fakeSocketfilterfwPath,
            notifyutil: script("\(dir)/notifyutil", fakeNotifyutil),
            watcher: script("\(dir)/dnsmasq-watcher.zsh", renderDnsmasqWatcher()),
        )
    }
}

/// What the run left for the firewall: the stand-in socketfilterfw's changes, and the watcher's list of the paths it added.
private struct FirewallRun {
    let changes: [String]
    let added: [String]
}

/// Runs the watcher until it exits and expects the log: the stand-in dnsmasq's starts and stops, and "end" where scutil played its last step. term: SIGTERM goes to the watcher after "end", as launchd sends on bootout. SIGTERM exits 0; scutil ending exits 1, so launchd starts the watcher again. dnsmasq: the path the LaunchDaemon names, the stand-in by default; firewall: what socketfilterfw --listapps prints.
@discardableResult
private func watch(_ start: String, _ steps: [String], exits: Bool = false, term: Bool = false,
                   dnsmasq: String? = nil, firewall: String = "", expect expected: [String]) async throws -> FirewallRun
{
    let scripts = Scripts.shared
    let dir = NSTemporaryDirectory() + "devsite-watcher-run-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let conf = "\(dir)/conf", fwList = "\(dir)/fw-list", fwLog = "\(dir)/fw-log"
    write(firewall, to: fwList)
    write("", to: fwLog)
    let wanted = expected.map { $0.replacingOccurrences(of: confMark, with: conf) }
    let log = "\(dir)/log", looks = "\(dir)/looks", addresses = "\(dir)/addresses", stepsFile = "\(dir)/steps"
    let late = "\(dir)/late", linesBeforeEnd = wanted.firstIndex(of: "end") ?? 0
    write("", to: log)
    write("", to: looks)
    write("\(start == "up" ? tailnetLine : lanLine)\n", to: addresses)
    write(steps.map { "\($0)\n" }.joined(), to: stepsFile)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-f", scripts.watcher, dnsmasq ?? scripts.dnsmasq, conf, scripts.socketfilterfw]
    var environment = [
        "PATH": "\(scripts.bin):/usr/bin:/bin", "DEVSITE_WATCHER_SETTLE": settle, "FAKE_LOG": log,
        "FAKE_TEST_PID": String(getpid()),
        "FAKE_LOOKS": looks, "FAKE_ADDRESSES": addresses, "FAKE_STEPS": stepsFile,
        "FAKE_LINES_BEFORE_END": "\(linesBeforeEnd)", "FAKE_LATE": late, "FAKE_FW_LIST": fwList, "FAKE_FW_LOG": fwLog,
        "DEVSITE_NOTIFYUTIL": scripts.notifyutil,
    ]
    environment["FAKE_HOLD"] = term ? "1" : nil
    environment["FAKE_EXITS"] = exits ? "1" : nil
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    guard try await waitForExit(process, log: log, term: term) else {
        return FirewallRun(changes: [], added: [])
    }
    if FileManager.default.fileExists(atPath: late) {
        Issue.record("the log did not hold its \(linesBeforeEnd) lines before \"end\" within 30 s")
    }
    let lines = fileLines(log)
    #expect(process.terminationStatus == (term ? 0 : 1), "log: \(lines)")
    #expect(lines == wanted, "log: \(lines)")
    return FirewallRun(changes: fileLines(fwLog), added: fileLines("\(dir)/dnsmasq-firewall-added"))
}

private func fileLines(_ path: String) -> [String] {
    (readText(path) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").map(String.init)
}

/// Waits until the watcher exits, after a SIGTERM once scutil logs "end" when term; false, with the issue recorded, when it does not. Each wait has its own limit, as a machine busy with the other tests runs the scripts slowly.
private func waitForExit(_ process: Process, log: String, term: Bool) async throws -> Bool {
    if term {
        let ended = Date().addingTimeInterval(30)
        while readText(log)?.contains("end") != true, Date() < ended {
            try await Task.sleep(for: .milliseconds(20))
        }
        if readText(log)?.contains("end") != true {
            Issue.record("the watcher did not reach its last step within 30 s")
        }
        process.terminate()
    }
    let exited = Date().addingTimeInterval(10)
    while process.isRunning, Date() < exited {
        try await Task.sleep(for: .milliseconds(20))
    }
    guard !process.isRunning else {
        kill(process.processIdentifier, SIGKILL)
        Issue.record("the watcher did not exit within 10 s, log: \(readText(log) ?? "")")
        return false
    }
    return true
}

/// Stands for the run's config path in an expected line.
private let confMark = "<conf>"
private let started = "start --keep-in-foreground --conf-file=\(confMark)"

@Test func `with Tailscale up when the watcher starts, dnsmasq starts with no notification, and scutil ending stops it`(
) async throws {
    try await watch("up", [], expect: [started, "end", "stop"])
}

@Test func `with Tailscale down when the watcher starts, dnsmasq does not start`() async throws {
    try await watch("down", [], expect: ["end"])
}

@Test func `when Tailscale comes up with a burst of notifications, one start after the burst settles`() async throws {
    try await watch(
        "down", ["up", "event", "0.02", "event", "0.02", "event", "event", "settled"],
        expect: [started, "end", "stop"],
    )
}

@Test func `when Tailscale goes down with a burst, one stop`() async throws {
    try await watch("up", ["down", "event", "0.02", "event", "event", "settled"], expect: [started, "stop", "end"])
}

@Test func `down, then up, each a settled change: one stop, then one start`() async throws {
    try await watch(
        "up", ["down", "event", "event", "settled", "up", "event", "0.02", "event", "settled"],
        expect: [started, "stop", started, "end", "stop"],
    )
}

@Test func `when Tailscale drops and returns inside one burst, the settled state is unchanged, so nothing runs`(
) async throws {
    try await watch(
        "up",
        ["down", "event", "0.02", "up", "event", "event", "settled"],
        expect: [started, "end", "stop"],
    )
}

@Test func `notifications with no change to the Tailscale IP: nothing runs`() async throws {
    try await watch("up", ["event", "settled", "event", "event", "settled"], expect: [started, "end", "stop"])
}

@Test func `an address in 100.0.0.0/8 outside Tailscale's 100.64.0.0/10: dnsmasq does not start`() async throws {
    try await watch("down", ["other", "event", "event", "settled"], expect: ["end"])
}

@Test func `dnsmasq exits on its own: the watcher waits for the next settled change, then starts it again`(
) async throws {
    try await watch(
        "up",
        ["event", "event", "settled"],
        exits: true,
        expect: [started, "exited", started, "exited", "end"],
    )
}

@Test func `SIGTERM, as launchd sends on bootout: the watcher stops dnsmasq and exits 0`() async throws {
    try await watch("up", [], term: true, expect: [started, "end", "stop"])
}

/// The stand-in dnsmasq in a scratch Homebrew prefix.
private func cellar() throws -> (link: String, real: String) {
    try homebrewDnsmasq(
        prefix: NSTemporaryDirectory() + "devsite-cellar-\(UUID().uuidString)",
        program: Scripts.shared.dnsmasq,
    )
}

private func listed(_ path: String, _ state: String) -> String {
    "14 : \(path) \n             (\(state) incoming connections)\n"
}

@Test func `before dnsmasq starts, the watcher adds its Cellar path to the firewall as allowed and records it`(
) async throws {
    let (link, real) = try cellar()
    let run = try await watch("up", [], dnsmasq: link, expect: [started, "end", "stop"])
    #expect(run.changes == ["--add \(real)", "--unblockapp \(real)"])
    #expect(run.added == [real])
}

@Test func `a Cellar path the firewall already lists is allowed again, with no add and no record`() async throws {
    let (link, real) = try cellar()
    let run = try await watch(
        "up", [], dnsmasq: link, firewall: "ALF: total number of apps = 1 \n\n" + listed(real, "Block"),
        expect: [started, "end", "stop"],
    )
    #expect(run.changes == ["--unblockapp \(real)"])
    #expect(run.added.isEmpty)
}

@Test func `firewall entries of dnsmasq Cellar paths that no longer exist are removed; other entries stay`(
) async throws {
    let (link, real) = try cellar()
    let gone = real.replacingOccurrences(of: "/2.93/", with: "/2.92/")
    let firewall = listed(gone, "Allow") + listed("/Applications/Other.app/Contents/MacOS/Other", "Allow")
        + listed("/opt/gone/bin/dnsmasq", "Allow")
    let run = try await watch("up", [], dnsmasq: link, firewall: firewall, expect: [started, "end", "stop"])
    #expect(run.changes == ["--remove \(gone)", "--add \(real)", "--unblockapp \(real)"])
}

@Test func `with Tailscale down, the watcher leaves the firewall alone`() async throws {
    let (link, _) = try cellar()
    let run = try await watch("down", [], dnsmasq: link, expect: ["end"])
    #expect(run.changes.isEmpty)
}

@Test func `the node's restart notification restarts a running dnsmasq once`() async throws {
    try await watch("up", ["restart", "settled"], expect: [started, "stop", started, "end", "stop"])
}

@Test func `the node's restart notification while Tailscale is down starts nothing`() async throws {
    try await watch("down", ["restart", "settled"], expect: ["end"])
}
