// The one way the node and the setup run a program and wait for its answer (`tailscale`, `brew`, `security`): where they look for it, its environment, and its time limit. A program the user sees and types into (`sudo`, `brew install`) runs in the terminal instead (Sources/DevsiteSteps/Context.swift).
import Foundation

/// How long a program may take, by what can hold it up.
package enum TimeLimit {
    /// It reads this machine: `ps`, `lsof`, `launchctl print`.
    package static let read = 15.0
    /// It starts an interpreter, checks signatures, or may ask the network: `brew`, `codesign`, `security verify-cert`.
    package static let slow = 60.0
    /// macOS may hold it with a Keychain prompt, which the user answers.
    package static let prompt = 300.0
}

/// What a program gave: its exit status, its stdout trimmed and as printed, and whether it could not start at all (not on PATH), when status is 1. A program past its time limit, or ended by a signal, has status 1 too.
package struct ProgramResult: Sendable {
    package let status: Int32
    package let out: String
    package let raw: String
    package let missing: Bool

    init(status: Int32, raw: String, missing: Bool) {
        self.status = status
        self.raw = raw
        self.missing = missing
        out = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let notStarted = ProgramResult(status: 1, raw: "", missing: true)

    /// stdout as printed, or nil when the program is missing, failed, or ran past its time limit.
    package var succeeded: String? {
        status == 0 ? raw : nil
    }
}

/// The environment with Homebrew's bin directories after PATH: launchd gives the node no shell PATH, and over `ssh <machine> <command>` PATH is only /usr/bin:/bin:/usr/sbin:/sbin.
package func withHomebrewPath(_ env: [String: String]) -> [String: String] {
    let given = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
    let homebrew = [systemPath(env, ["opt", "homebrew", "bin"]), systemPath(env, ["usr", "local", "bin"])]
    return env.merging(["PATH": (given + homebrew.filter { !given.contains($0) }).joined(separator: ":")]) { $1 }
}

/// A bare name is looked up on PATH, as a shell does, then in Homebrew's bin directories.
package func programPath(_ name: String, env: [String: String]) -> String? {
    if name.contains("/") {
        return FileManager.default.isExecutableFile(atPath: name) ? name : nil
    }
    return (withHomebrewPath(env)["PATH"] ?? "").split(separator: ":").map { "\($0)/\(name)" }
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// One run of a program with no terminal: its stdout comes back, its stderr is dropped, and its stdin is closed.
package struct ProgramCall: Sendable {
    let program: String
    let args: [String]
    let env: [String: String]
    let seconds: Double
    /// The directory the program runs in; nil for this process's own.
    package var cwd: String?
    /// Written to the program's stdin, so a secret never shows in the process list as an argument would.
    package var input: String?

    /// seconds: past them the program and its children are stopped, and the run reads as failed.
    package init(_ program: String, _ args: [String], env: [String: String], seconds: Double) {
        self.program = program
        self.args = args
        self.env = env
        self.seconds = seconds
    }

    /// Off the caller's thread, for a caller on an event loop or in a task.
    package func run() async -> ProgramResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: runNow()) }
        }
    }

    /// As `run`, on the caller's thread.
    package func runNow() -> ProgramResult {
        guard let path = programPath(program, env: env) else { return .notStarted }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.environment = withHomebrewPath(env)
        if let cwd {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let deadline = DispatchTime.now() + seconds
        do { try process.run() } catch { return .notStarted }
        if let stdin, let input {
            write(input, to: stdin.fileHandleForWriting)
        }
        // Read before the wait: a full pipe would hold the program, and the wait with it.
        guard let data = read(out.fileHandleForReading.fileDescriptor, until: deadline),
              exited.wait(timeout: deadline) == .success
        else {
            stop(process)
            return ProgramResult(status: 1, raw: "", missing: false)
        }
        return ProgramResult(
            status: process.terminationReason == .exit ? process.terminationStatus : 1,
            raw: String(bytes: data, encoding: .utf8) ?? "",
            missing: false,
        )
    }
}

/// On a thread of its own, as the global queue can have none free: a program that never reads would hold the write once the pipe is full, until it ends. One that exits before it reads gives an error here, in place of a SIGPIPE that ends this process.
private func write(_ input: String, to writer: FileHandle) {
    _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
    Thread.detachNewThread {
        try? writer.write(contentsOf: Data(input.utf8))
        try? writer.close()
    }
}

/// All the program prints until its stdout closes; nil at the deadline, as a child it left behind can hold the pipe open.
private func read(_ descriptor: Int32, until deadline: DispatchTime) -> Data? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let now = DispatchTime.now()
        guard now < deadline else { return nil }
        let left = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1
        var waited = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&waited, 1, Int32(clamping: left)) > 0 else { continue }
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count > 0 {
            data.append(contentsOf: buffer[..<count])
        } else if count == 0 || errno != EINTR {
            return data
        }
    }
}

/// Foundation starts a program in a process group of its own, whose id is the program's pid, so the signal also reaches the programs it started, after its own end too: `brew` is a shell script that runs ruby. What is left a second after SIGTERM gets SIGKILL.
private func stop(_ process: Process) {
    let group = -process.processIdentifier
    guard kill(group, SIGTERM) == 0 else { return process.terminate() }
    let deadline = DispatchTime.now() + 1
    while kill(group, 0) == 0, DispatchTime.now() < deadline {
        usleep(10000)
    }
    kill(group, SIGKILL)
}
