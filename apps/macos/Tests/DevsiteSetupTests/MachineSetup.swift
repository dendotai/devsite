// The parts of the scratch machine that only the setup's tests use: a node that devsite.app's register starts, the requests the node got, and the terminal a person answers the setup's prompt on.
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

    /// With DEVSITE_SCENARIOS_FILE set (`scripts/scenarios`), each setup run appends what it printed to that file, so every flow's words read as one transcript.
    func recordScenario(_ args: [String], keys: String?, _ result: Run) {
        guard args.first == "setup", let file = ProcessInfo.processInfo.environment["DEVSITE_SCENARIOS_FILE"] else {
            return
        }
        let typed = keys.map { "   (keys: \($0.debugDescription))" } ?? ""
        let block = """
        ## \(Test.current?.displayName ?? "a setup run")

        ```text
        $ devsite \(args.joined(separator: " "))\(typed)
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

/// Runs the built program, with no calls; with keys, its stdin is a terminal the keys are typed on once the prompt is out, as a person types them: the program's raw mode is on by then.
func runProgram(
    _ args: [String], env: [String: String], cwd: String, keys: String?,
) -> Run {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: devsiteProgram)
    process.arguments = args
    process.environment = env
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    var terminal: Int32 = -1, stdinSide: Int32 = -1
    if keys != nil {
        openpty(&terminal, &stdinSide, nil, nil, nil)
        process.standardInput = FileHandle(fileDescriptor: stdinSide, closeOnDealloc: true)
    } else {
        process.standardInput = FileHandle.nullDevice
    }
    defer {
        if terminal >= 0 {
            close(terminal)
        }
    }
    try? process.run()
    var stdout = Data()
    if let keys {
        while String(bytes: stdout, encoding: .utf8)?.contains("Apply these changes?") != true {
            let chunk = out.fileHandleForReading.availableData
            if chunk.isEmpty {
                break
            }
            stdout.append(chunk)
        }
        let typed = Array(keys.utf8)
        _ = Darwin.write(terminal, typed, typed.count)
    }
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
