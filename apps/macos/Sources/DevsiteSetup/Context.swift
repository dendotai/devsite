// What the machine commands (`doctor`, and the setup after it) read from the process and run: the environment, the folder, stdout, and each program they ask. Tests run the `devsite` program as a process, with stand-in programs on PATH and scratch folders in the environment.
import DevsiteMachine
import Foundation

struct Context {
    let env: [String: String]
    let cwd: String

    /// A path outside the home: root-owned files, /Applications, and the programs devsite runs by their full path.
    func systemPath(_ parts: String...) -> String {
        DevsiteMachine.systemPath(env, parts)
    }

    var home: String {
        userHome(env)
    }

    var supportDir: String {
        DevsiteMachine.supportDir(env)
    }

    var settingsFile: String {
        DevsiteMachine.settingsFile(env)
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

    var userId: Int {
        env.devsite.userId ?? Int(getuid())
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

/// The plan, the steps handed to the user, and the fix lines name a manual setting in these words, so the user looks for it once.
func manualNote(_ key: String) -> String {
    "\(key) is manual in your devsite settings"
}

func plural(_ count: Int, _ one: String, _ many: String) -> String {
    "\(count) \(count == 1 ? one : many)"
}

extension Context {
    /// sudo keeps the caller's PATH, so a root step that names `caddy` needs Homebrew's directories on it.
    private var childEnv: [String: String] {
        withHomebrewPath(env)
    }

    /// Runs a program with no terminal, in the directory of the command.
    func exec(_ program: String, _ args: [String], seconds: Double) -> ProgramResult {
        exec(program, args, input: nil, seconds: seconds)
    }

    /// input: written to the program's stdin, so a secret never shows in the process list as an argument would.
    func exec(_ program: String, _ args: [String], input: String?, seconds: Double) -> ProgramResult {
        var call = ProgramCall(program, args, env: env, seconds: seconds)
        call.cwd = cwd
        call.input = input
        return call.runNow()
    }

    /// The settings file; one devsite cannot use stops the command.
    func readSettings() -> Result<Settings, StopError> {
        DevsiteMachine.readSettings(env).mapError { StopError($0.message) }
    }
}

extension Context {
    /// Runs a program where the user sees it, sharing the terminal (a sudo password prompt needs it); its exit status, 1 when it cannot start. The child stays in this process's group, the one the terminal hands its input to: Foundation's Process starts it in a group of its own, where its first read of the terminal stops it.
    func runInTerminal(_ program: String, _ args: [String]) -> Int32 {
        guard let path = programPath(program, env: env) else { return 1 }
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
