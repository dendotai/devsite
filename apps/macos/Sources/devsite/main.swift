// The app's devsite program. `devsite setup` sets up this machine, `devsite doctor` checks it, `devsite ca export` prints its CA root, and `devsite uninstall` removes what the setup wrote (Sources/DevsiteSetup). `devsite node` runs the node until launchd stops it (ADR 0005). Its first line on stdout names the port it listens on, so a test that asks for port 0 learns the port the OS gave. DEVSITE_PEER_PORT gives two test nodes on one machine their shared port for each other.
// --log appends stdout and stderr to ~/Library/Logs/devsite/node.log: the app's agent plist passes it, because a plist inside the app cannot name the user's home folder.
import DevsiteNode
import DevsiteSetup
import DevsiteUpdater
import Foundation
import Security

let usage = """
usage: devsite node [--port <n>] [--log]
       devsite setup [--dry-run] [--ca -] [--tailscale-secret -] [--peer-port <machine>=<port>]
       devsite doctor
       devsite ca export
       devsite opened-from-finder
       devsite store-secret < secret
       devsite uninstall
       devsite caddy-files <dir> [--page <file>]
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
if args == ["store-secret"] {
    let secret = String(bytes: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !secret.isEmpty else { fail("devsite store-secret: no secret on stdin") }
    do {
        try storeSecret(secret)
    } catch .notOwner {
        fail("devsite store-secret: another program stored the secret; `security delete-generic-password` deletes it")
    } catch let .status(status) where status == errSecInteractionNotAllowed {
        // The setup then runs `security unlock-keychain`.
        FileHandle.standardError.write(Data("devsite store-secret: the login Keychain is locked\n".utf8))
        exit(keychainLockedStatus)
    } catch let .status(status) {
        fail("devsite store-secret: the login Keychain refused the secret (OSStatus \(status))")
    }
    exit(0)
}

if args == ["ca", "export"] {
    await exit(caExportCommand(env: ProcessInfo.processInfo.environment, cwd: FileManager.default.currentDirectoryPath))
}

if args.first == "setup" {
    await exit(setupCommand(
        args: Array(args.dropFirst()), env: ProcessInfo.processInfo.environment,
        cwd: FileManager.default.currentDirectoryPath,
    ))
}

if args == ["doctor"] {
    await exit(doctorCommand(env: ProcessInfo.processInfo.environment, cwd: FileManager.default.currentDirectoryPath))
}

if args == ["opened-from-finder"] {
    await exit(openedFromFinderCommand(
        env: ProcessInfo.processInfo.environment,
        cwd: FileManager.default.currentDirectoryPath,
    ))
}

if args == ["uninstall"] {
    await exit(uninstallCommand(
        env: ProcessInfo.processInfo.environment,
        cwd: FileManager.default.currentDirectoryPath,
    ))
}

if args.first == "caddy-files" {
    exit(caddyFilesCommand(args: Array(args.dropFirst())))
}

guard args.first == "node" else { fail(usage) }
args.removeFirst()

var portText: String?
var toLog = false
while let arg = args.first {
    args.removeFirst()
    if arg == "--log" {
        toLog = true
    } else if arg == "--port", let value = args.first {
        args.removeFirst()
        portText = value
    } else if arg.hasPrefix("--port=") {
        portText = String(arg.dropFirst("--port=".count))
    } else {
        fail(usage)
    }
}

let port: Int
if let portText {
    guard let number = Int(portText), (0 ... 65535).contains(number) else {
        fail("--port must be a port number, not \"\(portText)\"")
    }
    port = number
} else {
    port = nodePort
}

let env = ProcessInfo.processInfo.environment

if toLog {
    let file = nodeLogFile(env)
    try? FileManager.default.createDirectory(
        atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
    )
    let log = open(file, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    guard log >= 0 else { fail("devsite node: cannot open \(file)") }
    dup2(log, STDOUT_FILENO)
    dup2(log, STDERR_FILENO)
    close(log)
}

var peerPort: Int?
if let peerText = env["DEVSITE_PEER_PORT"] {
    guard let number = Int(peerText), (1 ... 65535).contains(number) else {
        fail("DEVSITE_PEER_PORT must be a port number, not \"\(peerText)\"")
    }
    peerPort = number
}

// Only the release workflow builds with PUBLISHED_RELEASE (apps/macos/build.sh --published-release), so a local build never replaces itself (ADR 0008).
#if PUBLISHED_RELEASE
    let updater: (any NodeUpdater)? = SparkleUpdater()
#else
    let updater: (any NodeUpdater)? = env["DEVSITE_UPDATER_LOG"].map { RecordingUpdater(log: $0) }
#endif

do {
    let node = try startNode(port: port, peerPort: peerPort, env: env, updater: updater)
    print("devsite node: listening on 127.0.0.1:\(node.port)")
    fflush(stdout)
    node.run()
} catch NodeError.portTaken {
    fail("devsite node: another process listens on 127.0.0.1:\(port); `lsof -i :\(port)` names it")
} catch {
    fail("devsite node: \(error)")
}
