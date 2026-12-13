// A program the node runs and waits on (`tailscale`, `security`), with a time limit, off the event loop.
import Foundation

/// The program's stdout, or nil when it is missing, fails, or runs past the limit.
func run(_ program: String, _ args: [String], env: [String: String], seconds: Double) async -> String? {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: runNow(program, args, env: env, seconds: seconds))
        }
    }
}

/// A bare name is looked up on the node's PATH, as a shell does.
func programPath(_ name: String, env: [String: String]) -> String? {
    if name.contains("/") {
        return FileManager.default.isExecutableFile(atPath: name) ? name : nil
    }
    let dirs = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":")
    return dirs.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// As `run`, on the caller's thread, for work that runs on a queue of its own.
func runNow(_ program: String, _ args: [String], env: [String: String], seconds: Double) -> String? {
    guard let path = programPath(program, env: env) else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    process.environment = env
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let limit = DispatchWorkItem { process.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: limit)
    // Read before the wait: a full pipe would hold the program, and the wait with it.
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    limit.cancel()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
    return String(bytes: data, encoding: .utf8)
}
