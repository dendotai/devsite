// What the machine commands (`doctor`, and the setup after it) read from the process and run: the environment, the folder, stdout, and each program they ask. Tests run the `devsite` program as a process, with stand-in programs on PATH and scratch folders in the environment.
import DevsiteMachine
import Foundation

package struct Context {
    package let env: [String: String]
    package let cwd: String

    /// A path outside the home: root-owned files, /Applications, and the programs devsite runs by their full path.
    package func systemPath(_ parts: String...) -> String {
        DevsiteMachine.systemPath(env, parts)
    }

    package var home: String {
        userHome(env)
    }

    package var supportDir: String {
        DevsiteMachine.supportDir(env)
    }

    package var settingsFile: String {
        DevsiteMachine.settingsFile(env)
    }

    package var nodeLog: String {
        nodeLogFile(env)
    }

    package var appPath: String {
        systemPath("Applications", "devsite.app")
    }

    package var appNode: String {
        "\(appPath)/Contents/MacOS/devsite"
    }

    package var userId: Int {
        env.devsite.userId ?? Int(getuid())
    }

    /// NO_COLOR: https://no-color.org. The basic 8 colours take the terminal theme's palette.
    package let paint: Paint

    package init(env: [String: String], cwd: String) {
        self.env = env
        self.cwd = cwd
        paint = Paint(enabled: isatty(STDOUT_FILENO) == 1 && (env["NO_COLOR"] ?? "").isEmpty)
    }

    package func write(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    package func writeError(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    /// A command run as root refuses, naming why it needs no sudo and the command to run as yourself; true when it refused.
    package func refuseRoot(_ command: String, sudoNote: String, rerun: String) -> Bool {
        guard userId == 0 else { return false }
        writeError("""
        devsite \(command) is running as root.
        Run it as yourself, without sudo — \(sudoNote):
          \(rerun)\n
        """)
        return true
    }
}

package struct Paint {
    package let enabled: Bool

    package func callAsFunction(_ style: Style, _ text: String) -> String {
        enabled ? "\u{1B}[\(style.rawValue)m\(text)\u{1B}[0m" : text
    }
}

/// SGR codes.
package enum Style: Int {
    case bold = 1
    case dim = 2
    case red = 31
    case green = 32
    case yellow = 33
    case cyan = 36
}

/// The message a command prints when it stops: a repo or a settings file it cannot use.
package struct StopError: Error {
    package let message: String

    package init(_ message: String) {
        self.message = message
    }
}

/// The plan, the steps handed to the user, and the fix lines name a manual setting in these words, so the user looks for it once.
package func manualNote(_ key: String) -> String {
    "\(key) is manual in your devsite settings"
}

/// 0.3 for 300 ms, 5 for 5000 ms.
package func formatSeconds(_ seconds: Double) -> String {
    seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
}

package func plural(_ count: Int, _ one: String, _ many: String) -> String {
    "\(count) \(count == 1 ? one : many)"
}

package extension Context {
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

package extension Context {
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
