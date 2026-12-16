// A dev server's process as an agent starts it: `cd <directory> && bun run dev`, with no terminal. perl is the agent, a program that is neither a shell nor a package manager, and `bun` is a link to `cat`, which waits on a pipe named `run` as a dev server waits for requests.
import Foundation
import Testing

final class StartedByAgent {
    /// The directory of the app, by its real path, as `lsof` gives it.
    let dir: String
    /// The process of the dev server.
    let pid: Int

    var startLine: String {
        "cd \(dir) && bun run dev"
    }

    init() async throws {
        let made = FileManager.default.temporaryDirectory.appending(path: "devsite-app-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        let real = try #require(realpath(made, nil))
        defer { free(real) }
        dir = String(cString: real)
        try FileManager.default.createSymbolicLink(atPath: "\(made)/bun", withDestinationPath: "/bin/cat")
        try #require(mkfifo("\(made)/run", 0o600) == 0)
        // The fork leaves the process group, so setsid can drop the terminal of the one who runs the tests.
        let agent = "use POSIX 'setsid'; exit if fork; setsid(); system($ARGV[0])"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", agent, "cd '\(dir)' && bun run dev"]
        process.environment = ["PATH": "\(dir):/usr/bin:/bin"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        pid = try await Self.devServer(in: dir)
    }

    deinit {
        kill(pid_t(pid), SIGKILL)
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// The process that runs `bun run dev` in the directory.
    private static func devServer(in dir: String) async throws -> Int {
        var found: Int?
        _ = await eventually(within: 60) {
            found = pids(named: "cat").first { cwd(of: $0) == dir }.map(Int.init)
            return found != nil
        }
        return try #require(found, "no process runs `bun run dev` in \(dir)")
    }

    private static func pids(named name: String) -> [pid_t] {
        var all = [pid_t](repeating: 0, count: 16384)
        let bytes = proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size))
        return all.prefix(Int(max(bytes, 0))).filter { pid in
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            return path.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } }?
                .hasSuffix("/\(name)") ?? false
        }
    }

    private static func cwd(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            raw.baseAddress.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) }
        }
    }
}
