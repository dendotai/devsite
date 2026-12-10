// What the machine commands (`doctor`, and the setup after it) read from the process and run: the environment, the folder, stdout, and each program they ask. Tests run the `devsite` program as a process, with stand-in programs on PATH and scratch folders in the environment.
import DevsiteNode
import Foundation

/// The environment variables the commands read; tests set them, so no run reads this machine's real setup:
/// DEVSITE_USER_HOME (devsite's files in the home), DEVSITE_SYSTEM_ROOT (the paths outside the home), DEVSITE_BREW_PREFIX (in place of `brew --prefix`), DEVSITE_CADDY_ADMIN (Caddy's admin API), DEVSITE_NODE (the devsite node), DEVSITE_UID (the user id), and NO_COLOR. devsite.app's launcher sets DEVSITE_PROGRAM, the devsite program of the copy that was double-clicked.
struct Context {
    let env: [String: String]
    let cwd: String

    /// A path outside the home: root-owned files, /Applications, and the programs devsite runs by their full path.
    func systemPath(_ parts: String...) -> String {
        let root = env["DEVSITE_SYSTEM_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? "/"
        return parts.reduce(root) { ($0 as NSString).appendingPathComponent($1) }
    }

    var home: String {
        userHome(env)
    }

    var supportDir: String {
        "\(home)/Library/Application Support/devsite"
    }

    var settingsFile: String {
        "\(supportDir)/config.json"
    }

    var nodeLog: String {
        nodeLogFile(env)
    }

    var appPath: String {
        systemPath("Applications", "devsite.app")
    }

    var appNode: String {
        "\(appPath)/Contents/MacOS/devsite"
    }

    /// An empty DEVSITE_UID must not count, or it would read as root.
    var userId: Int {
        env["DEVSITE_UID"].flatMap { $0.isEmpty ? nil : Int($0) } ?? Int(getuid())
    }

    /// NO_COLOR: https://no-color.org. The basic 8 colours take the terminal theme's palette.
    let paint: Paint

    init(env: [String: String], cwd: String) {
        self.env = env
        self.cwd = cwd
        paint = Paint(enabled: isatty(STDOUT_FILENO) == 1 && (env["NO_COLOR"] ?? "").isEmpty)
    }

    func write(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    func writeError(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    /// A command run as root refuses, naming why it needs no sudo and the command to run as yourself; true when it refused.
    func refuseRoot(_ command: String, sudoNote: String, rerun: String) -> Bool {
        guard userId == 0 else { return false }
        writeError("""
        devsite \(command) is running as root.
        Run it as yourself, without sudo — \(sudoNote):
          \(rerun)\n
        """)
        return true
    }
}

struct Paint {
    let enabled: Bool

    func callAsFunction(_ style: Style, _ text: String) -> String {
        enabled ? "\u{1B}[\(style.rawValue)m\(text)\u{1B}[0m" : text
    }
}

/// SGR codes.
enum Style: Int {
    case bold = 1
    case dim = 2
    case red = 31
    case green = 32
    case yellow = 33
    case cyan = 36
}

/// The message a command prints when it stops: a repo or a settings file it cannot use.
struct StopError: Error {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

func plural(_ count: Int, _ one: String, _ many: String) -> String {
    "\(count) \(count == 1 ? one : many)"
}

/// What a program gave: its exit status, its stdout trimmed, and whether it could not start at all (not on PATH), when status is 1.
struct CommandResult {
    let status: Int32
    let out: String
    let raw: String
    let missing: Bool
}

extension Context {
    /// Over `ssh <machine> <command>` PATH is only /usr/bin:/bin:/usr/sbin:/sbin, with no Homebrew.
    private var homebrewBinDirs: [String] {
        [systemPath("opt", "homebrew", "bin"), systemPath("usr", "local", "bin")]
    }

    private var searchDirs: [String] {
        let given = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        return given + homebrewBinDirs.filter { !given.contains($0) }
    }

    /// sudo keeps the caller's PATH, so a root step that names `caddy` needs Homebrew's directories on it.
    var childEnv: [String: String] {
        env.merging(["PATH": searchDirs.joined(separator: ":")]) { $1 }
    }

    /// A bare name is looked up on PATH, as a shell does, then in Homebrew's bin directories.
    func programPath(_ name: String) -> String? {
        if name.contains("/") {
            return FileManager.default.isExecutableFile(atPath: name) ? name : nil
        }
        return searchDirs.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs a program with no terminal: its stdout comes back, its stderr is dropped, and its stdin is closed. A program past `seconds` is stopped and reads as failed.
    func exec(_ program: String, _ args: [String]) -> CommandResult {
        exec(program, args, seconds: nil, extraEnv: [:])
    }

    func exec(_ program: String, _ args: [String], seconds: Double) -> CommandResult {
        exec(program, args, seconds: seconds, extraEnv: [:])
    }

    func exec(_ program: String, _ args: [String], extraEnv: [String: String]) -> CommandResult {
        exec(program, args, seconds: nil, extraEnv: extraEnv)
    }

    /// input: written to the program's stdin, so a secret never shows in the process list as an argument would.
    func exec(_ program: String, _ args: [String], input: String) -> CommandResult {
        exec(program, args, seconds: nil, extraEnv: [:], input: Data(input.utf8))
    }

    private func exec(
        _ program: String, _ args: [String], seconds: Double?, extraEnv: [String: String], input: Data? = nil,
    ) -> CommandResult {
        guard let path = programPath(program) else {
            return CommandResult(status: 1, out: "", raw: "", missing: true)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.environment = childEnv.merging(extraEnv) { $1 }
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        do { try process.run() } catch {
            return CommandResult(status: 1, out: "", raw: "", missing: true)
        }
        if let stdin, let input {
            // A program that exits before it reads gives EPIPE, which the throwing write reports, once SIGPIPE is ignored.
            signal(SIGPIPE, SIG_IGN)
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }
        let limit = DispatchWorkItem { process.terminate() }
        if let seconds {
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: limit)
        }
        // Read before the wait: a full pipe would hold the program, and the wait with it.
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        limit.cancel()
        let raw = String(bytes: data, encoding: .utf8) ?? ""
        let status = process.terminationReason == .exit ? process.terminationStatus : 1
        return CommandResult(
            status: status, out: raw.trimmingCharacters(in: .whitespacesAndNewlines), raw: raw, missing: false,
        )
    }
}

extension Context {
    /// Runs a program where the user sees it, sharing the terminal (a sudo password prompt needs it); its exit status, 1 when it cannot start. The child stays in this process's group, the one the terminal hands its input to: Foundation's Process starts it in a group of its own, where its first read of the terminal stops it.
    func runInTerminal(_ program: String, _ args: [String]) -> Int32 {
        guard let path = programPath(program) else { return 1 }
        let argv = ([path] + args).map { strdup($0) } + [nil]
        let envp = childEnv.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addchdir_np(&actions, cwd)
        for descriptor in STDIN_FILENO ... STDERR_FILENO {
            posix_spawn_file_actions_addinherit_np(&actions, descriptor)
        }
        // Only the three standard descriptors pass on, and no ignored signal or signal mask of this process.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals)
        sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK),
        )
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attributes, argv, envp) == 0 else { return 1 }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        let killedBySignal = status & 0x7F != 0
        return killedBySignal ? 1 : (status >> 8) & 0xFF
    }
}

/// One HTTP answer: its status and body.
struct HttpAnswer {
    let status: Int
    let body: Data

    var succeeded: Bool {
        (200 ..< 300).contains(status)
    }

    func json() -> Any? {
        try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])
    }
}

/// A local call with no proxy, so the system's proxy settings never route a call to 127.0.0.1 elsewhere; nil when nothing answers in time.
func httpGet(_ url: String, seconds: Double) async -> HttpAnswer? {
    await httpGet(url, headers: [:], seconds: seconds)
}

func httpGet(_ url: String, headers: [String: String], seconds: Double) async -> HttpAnswer? {
    await httpSend(url, method: "GET", body: nil, headers: headers, seconds: seconds)
}

func httpPost(_ url: String, json body: Any, seconds: Double) async -> HttpAnswer? {
    let data = try? JSONSerialization.data(withJSONObject: body)
    return await httpSend(
        url, method: "POST", body: data, headers: ["content-type": "application/json"], seconds: seconds,
    )
}

func httpSend(
    _ url: String, method: String, body: Data?, headers: [String: String], seconds: Double,
) async -> HttpAnswer? {
    guard let target = URL(string: url) else { return nil }
    var request = URLRequest(url: target, timeoutInterval: seconds)
    request.httpMethod = method
    request.httpBody = body
    for (name, value) in headers {
        request.setValue(value, forHTTPHeaderField: name)
    }
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.timeoutIntervalForResource = seconds
    let session = URLSession(configuration: config)
    defer { session.finishTasksAndInvalidate() }
    guard let (data, response) = try? await session.data(for: request),
          let http = response as? HTTPURLResponse else { return nil }
    return HttpAnswer(status: http.statusCode, body: data)
}

/// Release versions as semantic-release writes them: major.minor.patch.
func isOlder(_ first: String, _ second: String) -> Bool {
    func parts(_ version: String) -> [Int] {
        version.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "-" }.prefix(3)
            .map { Int($0.prefix { $0.isNumber }) ?? 0 }
    }
    let (x, y) = (parts(first), parts(second))
    for i in 0 ..< 3 {
        let diff = (i < x.count ? x[i] : 0) - (i < y.count ? y[i] : 0)
        if diff != 0 {
            return diff < 0
        }
    }
    return false
}

/// A file's text, or nil when it cannot be read.
func readText(_ path: String) -> String? {
    try? String(contentsOfFile: path, encoding: .utf8)
}

func exists(_ path: String) -> Bool {
    FileManager.default.fileExists(atPath: path)
}
