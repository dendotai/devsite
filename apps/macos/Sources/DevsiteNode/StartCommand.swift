// The start command (#96): the line that last started a project's dev server, in the folder it ran in, for the offline page. The node finds it from the dev server's pid, so a client that is not the Vite plugin gets it too (ADR 0005).
import Foundation

struct StartCommand: Codable, Equatable, Sendable {
    let cwd: String
    let command: String
}

let npmEnvKeys = ["INIT_CWD", "npm_package_json", "npm_package_name", "npm_lifecycle_event"]

/// The npm values the dev server's process sends; only it can read them.
func npmEnv(of sent: Any?) -> [String: String] {
    guard let fields = sent as? [String: Any] else { return [:] }
    var env: [String: String] = [:]
    for key in npmEnvKeys {
        if let value = fields[key] as? String {
            env[key] = value
        }
    }
    return env
}

/// program: the executable, from ps's comm column, as a path can hold a space; rest: the arguments after it, with a leading space.
private struct Proc {
    let pid: Int
    let ppid: Int
    let tpgid: Int
    let tty: String?
    let program: String
    let rest: String
}

private func basename(_ path: String) -> String {
    path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
}

private func dirname(_ path: String) -> String {
    (path as NSString).deletingLastPathComponent
}

private func parseComms(_ text: String) -> [Int: String] {
    var comms: [Int: String] = [:]
    for line in text.split(separator: "\n") {
        if let match = line.wholeMatch(of: /\s*(\d+)\s+(.*)/), let pid = Int(match.1) {
            comms[pid] = String(match.2)
        }
    }
    return comms
}

private func parsePs(_ psText: String, _ commText: String) -> [Int: Proc] {
    let comms = parseComms(commText)
    var procs: [Int: Proc] = [:]
    for line in psText.split(separator: "\n") {
        guard let match = line.wholeMatch(of: /\s*(\d+)\s+(\d+)\s+(-?\d+)\s+(\S+)\s+(.*)/),
              let pid = Int(match.1), let ppid = Int(match.2), let tpgid = Int(match.3)
        else { continue }
        let args = String(match.5)
        // npm rewrites its title, and Linux's comm is a short name: then the program is the first word.
        let program: String = if let comm = comms[pid], args == comm || args.hasPrefix("\(comm) ") {
            comm
        } else {
            String(args.split(separator: " ", omittingEmptySubsequences: false).first ?? "")
        }
        // `??` on macOS and `?` on Linux: a process with no terminal.
        let tty = match.4.allSatisfy { $0 == "?" } ? nil : String(match.4)
        procs[pid] = Proc(
            pid: pid, ppid: ppid, tpgid: tpgid, tty: tty, program: program, rest: String(args.dropFirst(program.count)),
        )
    }
    return procs
}

private func isShell(_ proc: Proc) -> Bool {
    basename(proc.program).wholeMatch(of: /-?(?:sh|bash|zsh|dash|ksh|fish|tcsh|csh)/) != nil
}

/// An interactive shell takes no `-c` (`zsh -c …`, `bash -lc …`).
private func isInteractiveShell(_ proc: Proc) -> Bool {
    isShell(proc) && proc.rest.firstMatch(of: /\ -[a-zA-Z]*c(?:\ |$)/) == nil
}

/// The command as typed, with a package manager named by its own name; nil for any other program.
private func managerCommand(_ proc: Proc) -> String? {
    let name = basename(proc.program)
    if name.wholeMatch(of: /bunx?|npm|npx|pnpm|yarn/) != nil {
        return name + proc.rest
    }
    guard name == "node", let match = proc.rest.wholeMatch(of: /\ (\S+)(.*)/) else { return nil }
    // pnpm and yarn run as a node script: `node <path>/pnpm.cjs`, `node <path>/yarn-3.6.4.cjs`.
    guard let script = basename(String(match.1)).wholeMatch(of: /(pnpm|yarn|npm)(?:-cli|-[\d.]+)?(?:\.c?js)?/) else {
        return nil
    }
    return String(script.1) + match.2
}

/// ps drops quotes, so each of these was typed inside quotes, and the line would run another command.
private func needsQuotes(_ text: String) -> Bool {
    text.contains { "&|;<>$'\"`".contains($0) }
}

private func ancestors(_ procs: [Int: Proc], _ pid: Int) -> [Proc] {
    var chain: [Proc] = []
    var seen = Set<Int>()
    var next = procs[pid]
    while let proc = next, !seen.contains(proc.pid) {
        seen.insert(proc.pid)
        chain.append(proc)
        next = procs[proc.ppid]
    }
    return chain
}

/// At a terminal: the foreground job of the outermost terminal, as muxa and mprocs give each command a pty of its own; a job in the background leaves the shell in the foreground, so then the shell's child. With no terminal (an agent's shell, an IDE task): the topmost package-manager command below the first program that is neither one nor a shell.
private func typedIndex(_ chain: [Proc]) -> Int? {
    guard let dev = chain.first else { return nil }
    if dev.tty != nil {
        // The dev server itself has a terminal, so the filter is never empty.
        guard let outer = chain.last(where: { $0.tty != nil }) else { return nil }
        if let job = chain.firstIndex(where: { $0.pid == outer.tpgid }), !isInteractiveShell(chain[job]) {
            return job
        }
        return chain.indices.first { $0 + 1 < chain.count && isInteractiveShell(chain[$0 + 1]) }
    }
    var top: Int?
    for (i, proc) in chain.enumerated() {
        let manager = managerCommand(proc) != nil
        if i > 0, !manager, !isShell(proc) {
            break
        }
        if manager {
            top = i
        }
    }
    return top
}

/// pid: the process whose folder is the cwd, unless cwd is given.
struct Picked: Equatable {
    let pid: Int
    let command: String
    var cwd: String?
}

func pickStartCommand(ps psText: String, comms commText: String, pid: Int, env: [String: String]) -> Picked? {
    let chain = ancestors(parsePs(psText, commText), pid)
    guard let i = typedIndex(chain) else { return nil }
    let typed = chain[i]
    let command = managerCommand(typed) ?? typed.program + typed.rest
    if needsQuotes(command) {
        return nil
    }
    let npms = chain[...i].filter { managerCommand($0)?.hasPrefix("npm ") == true }
    if command.hasPrefix("npm "), npms.count == 1,
       let initCwd = env["INIT_CWD"], let packageJson = env["npm_package_json"],
       let packageName = env["npm_package_name"], let event = env["npm_lifecycle_event"],
       dirname(packageJson) != initCwd
    {
        let rebuilt = "npm run \(event) -w \(packageName)"
        return needsQuotes(rebuilt) ? nil : Picked(pid: typed.pid, command: rebuilt, cwd: initCwd)
    }
    return Picked(pid: typed.pid, command: command)
}

/// The program's stdout, or nil when it fails or runs past the time limit.
private func run(_ program: String, _ args: [String]) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = args
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let timer = DispatchWorkItem { process.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: timer)
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    timer.cancel()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
    return String(bytes: data, encoding: .utf8)
}

private func cwd(of pid: Int) -> String? {
    let out = run("/usr/sbin/lsof", ["-a", "-p", String(pid), "-d", "cwd", "-Fn"])
    return out?.split(separator: "\n").first { $0.hasPrefix("n") }.map { String($0.dropFirst()) }
}

/// Runs ps and lsof, so it blocks: the caller runs it off the event loop.
func findStartCommand(pid: Int, env: [String: String]) -> StartCommand? {
    guard let table = run("/bin/ps", ["-ww", "-A", "-o", "pid=,ppid=,tpgid=,tty=,args="]),
          let comms = run("/bin/ps", ["-ww", "-A", "-o", "pid=,comm="]),
          let picked = pickStartCommand(ps: table, comms: comms, pid: pid, env: env),
          let folder = picked.cwd ?? cwd(of: picked.pid)
    else { return nil }
    return StartCommand(cwd: folder, command: picked.command)
}

/// shown: the folder as the page names it (`~` for the home).
func startLine(of start: StartCommand, shown: (String) -> String) -> String {
    let folder = shown(start.cwd)
    let quote = { (text: Substring) in "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    let path = if folder.wholeMatch(of: /[A-Za-z0-9_@%+=:,.\/~-]*/) != nil {
        folder
    } else if folder.hasPrefix("~/") {
        "~/" + quote(folder.dropFirst(2))
    } else {
        quote(Substring(folder))
    }
    return "cd \(path) && \(start.command)"
}
