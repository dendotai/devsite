// The parts of the scratch machine that only the setup's tests use: a node that devsite.app's register starts, the requests the node got, and the terminal a person answers the setup's prompt on.
@testable import DevsiteCaddy
@testable import DevsiteSetup
import Foundation
import Testing

extension Machine {
    var devsiteDir: String {
        "\(prefix)/etc/devsite.d"
    }

    /// devsite.d as the setup writes it.
    func writeDevsiteFiles() {
        write(renderGuardFile(), to: "\(devsiteDir)/guard.caddy")
        // swiftlint:disable:next force_try
        write(try! renderNodeRoute(page: nodeDownPage), to: "\(devsiteDir)/node.caddy")
    }

    /// The file that is there while a Caddy of adminAnswers(whileUp: true) runs.
    var caddyUp: String {
        "\(dir)/caddy-up"
    }

    /// Each request Caddy's admin API got, as `<method> <path> <body>`.
    var adminRequests: [String] {
        ((try? String(contentsOfFile: "\(dir)/admin-requests.log", encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// The node also answers `extra` paths, and logs each request to nodeRequests.
    func nodeAnswers(extra: [String: (Int, String)]) throws {
        try nodeAnswers(projects: ["web": [:]], status: [:], peers: [], extra: extra, whileUp: false)
    }

    /// No node answers until devsite.app's register starts it, and the app's unregister stops it, as `open` with the app's launcher does; launchctl runs.
    func nodeStartsOnRegister() throws {
        try nodeStartsOnRegister(status: [:])
    }

    func nodeStartsOnRegister(status: [String: Any]) throws {
        try nodeAnswers(
            projects: ["web": [:]], status: status, peers: [], extra: ["/peer-ports": (200, "{}")], whileUp: true,
        )
        fake("launchctl", "exit 0")
        fake("open", """
        case "$*" in
        *'--args register') /usr/bin/touch '\(nodeUp)' ;;
        *'--args unregister') /bin/rm -f '\(nodeUp)' ;;
        esac
        """)
    }

    /// The file that is there while the node of nodeStartsOnRegister runs.
    var nodeUp: String {
        "\(dir)/node-up"
    }

    /// Each request the stand-in node got, as `<method> <path> <body>`.
    var nodeRequests: [String] {
        ((try? String(contentsOfFile: "\(dir)/node-requests.log", encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// With DEVSITE_SCENARIOS_FILE set (`scripts/scenarios`), each setup and uninstall run appends what it printed to that file, so every flow's words read as one transcript.
    func recordScenario(_ args: [String], input: Input, _ result: Run) {
        guard ["setup", "uninstall"].contains(args.first),
              let file = ProcessInfo.processInfo.environment["DEVSITE_SCENARIOS_FILE"]
        else {
            return
        }
        let piped = input.piped.map { _ in "<piped> | " } ?? ""
        let keys = input.keys.map(\.keys).joined()
        let typed = keys.isEmpty ? "" : "   (keys: \(keys.debugDescription))"
        let block = """
        ## \(Test.current?.displayName ?? "a setup run")

        ```text
        $ \(piped)devsite \(args.joined(separator: " "))\(typed)
        \(result.stdout)\(result.stderr)(exit \(result.status))
        ```


        """.replacingOccurrences(of: dir, with: "<machine>")
        // Tests run in parallel, so each append holds the file's lock.
        let transcript = open(file, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard transcript >= 0 else { return }
        defer { close(transcript) }
        flock(transcript, LOCK_EX)
        let bytes = Array(block.utf8)
        _ = Darwin.write(transcript, bytes, bytes.count)
    }
}

let applyPrompt = "Apply these changes?"

/// What a run reads. piped: stdin is a pipe that carries this text, and the terminal the program asks on is a separate one it opens through DEVSITE_TTY, as `--ca -` opens /dev/tty; with no pipe and some keys, stdin is the terminal. keys: each sequence is typed once its prompt is out.
struct Input {
    var piped: String?
    var keys: [(prompt: String, keys: String)] = []
}

/// The terminal a run's keys are typed on, and the side the program holds: its stdin, or, with a pipe on stdin, the terminal DEVSITE_TTY names.
private struct TestTerminal {
    var typed: Int32 = -1
    var programSide: Int32 = -1

    init(_ input: Input) {
        if !input.keys.isEmpty || input.piped != nil {
            openpty(&typed, &programSide, nil, nil, nil)
        }
    }

    func close(piped: Bool) {
        if typed >= 0 {
            Darwin.close(typed)
        }
        if piped, programSide >= 0 {
            Darwin.close(programSide)
        }
    }
}

/// Types each key sequence once its prompt is out on the program's stdout; the stdout read so far.
private func typeKeys(_ keys: [(prompt: String, keys: String)], _ out: Pipe, _ terminal: Int32) -> Data {
    var stdout = Data()
    var seen = 0
    for (prompt, sequence) in keys {
        let needle = Data(prompt.utf8)
        while true {
            if let found = stdout.range(of: needle, in: seen ..< stdout.count) {
                seen = found.upperBound
                break
            }
            let chunk = out.fileHandleForReading.availableData
            if chunk.isEmpty {
                break
            }
            stdout.append(chunk)
        }
        let bytes = Array(sequence.utf8)
        _ = Darwin.write(terminal, bytes, bytes.count)
    }
    return stdout
}

/// Runs the built program, with no calls. Each key sequence is typed once its prompt is out, as a person types it: the program's raw mode is on by then.
func runProgram(_ args: [String], env: [String: String], cwd: String, input: Input) -> Run {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: devsiteProgram)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    let terminal = TestTerminal(input)
    defer { terminal.close(piped: input.piped != nil) }
    var environment = env
    let stdinPipe = input.piped.map { _ in Pipe() }
    if let stdinPipe {
        process.standardInput = stdinPipe
        if environment["DEVSITE_TTY"] == nil, let name = ttyname(terminal.programSide) {
            environment["DEVSITE_TTY"] = String(cString: name)
        }
    } else {
        process.standardInput = terminal.programSide >= 0
            ? FileHandle(fileDescriptor: terminal.programSide, closeOnDealloc: true) : FileHandle.nullDevice
    }
    process.environment = environment
    try? process.run()
    if let stdinPipe, let piped = input.piped {
        try? stdinPipe.fileHandleForWriting.write(contentsOf: Data(piped.utf8))
        try? stdinPipe.fileHandleForWriting.close()
    }
    var stdout = typeKeys(input.keys, out, terminal.typed)
    stdout.append(out.fileHandleForReading.readDataToEndOfFile())
    let stderr = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return Run(
        status: process.terminationStatus,
        stdout: String(bytes: stdout, encoding: .utf8) ?? "",
        stderr: String(bytes: stderr, encoding: .utf8) ?? "",
        calls: [],
    )
}
