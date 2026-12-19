// devsite.app's main executable. With no arguments, as Finder launches it, it runs `devsite opened-from-finder`, which registers the node when every check is green and opens the setup in Terminal when one is red. `after-update`, which the devsite node runs at its start after an update, runs `devsite after-update` (ADR 0008). `register` and `unregister` register the node as the app's agent, so macOS names devsite with its icon in the "App Background Activity" notice and in Login Items.
// register() fails with "Operation not permitted" from a program a shell started; run it through `open` (`open -a devsite --args unregister`).
import Foundation
import ServiceManagement

let agent = SMAppService.agent(plistName: "ai.den.devsite.app.node.plist")

/// Finder gives an app no shell PATH, so `brew`, Caddy, and dnsmasq would read as missing; the user's login shell sets the PATH their terminal has. The program's path comes in an environment variable, because fish has no `$0` for an argument after `-c`.
/// The shell starts as `login` starts it, by a name that begins with a dash, because csh and tcsh reject `-l` beside `-c`; Process cannot set that name, so posix_spawn runs it.
func runInLoginShell(_ command: String) -> Int32 {
    let devsite = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/devsite").path
    let shell = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_shell) } ?? "/bin/zsh"
    let name = "-" + URL(fileURLWithPath: shell).lastPathComponent
    let environment = ProcessInfo.processInfo.environment.merging(["DEVSITE_PROGRAM": devsite]) { $1 }
    let args: [String] = [name, "-c", "exec \"$DEVSITE_PROGRAM\" \(command)"]
    let argv = args.map { strdup($0) } + [nil]
    let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { (argv + envp).forEach { free($0) } }
    var pid: pid_t = 0
    let spawned = posix_spawn(&pid, shell, nil, nil, argv, envp)
    guard spawned == 0 else {
        let reason = String(cString: strerror(spawned))
        FileHandle.standardError.write(Data("devsite: could not run \(shell): \(reason)\n".utf8))
        return 1
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1, errno == EINTR {}
    // The wait status holds a signal in its low 7 bits, else the exit code in the next byte.
    let signal = status & 0x7F
    return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
}

switch CommandLine.arguments.dropFirst().first {
case nil:
    exit(runInLoginShell("opened-from-finder"))
case "after-update":
    exit(runInLoginShell("after-update"))
case "register":
    do { try agent.register() } catch {
        FileHandle.standardError.write(Data("devsite: could not register the devsite node: \(error)\n".utf8))
        exit(1)
    }
case "unregister":
    do { try agent.unregister() } catch {
        FileHandle.standardError.write(Data("devsite: could not unregister the devsite node: \(error)\n".utf8))
        exit(1)
    }
default:
    FileHandle.standardError.write(Data("usage: devsite-app [register | unregister | after-update]\n".utf8))
    exit(2)
}
