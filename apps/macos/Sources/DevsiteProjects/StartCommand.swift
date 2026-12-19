// The start command (#96): the line that last started a project's dev server, in the folder it ran in, for the offline page. The node finds it from the dev server's pid, so a client that is not the Vite plugin gets it too (ADR 0005).
import DevsiteMachine
import DevsiteNodeApi
import Foundation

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

/// A package manager by its own name. rest: ps's text after the words the name stands for; namedArgs: how many of the exact arguments it stands for.
private struct Manager {
    let name: String
    let rest: String
    let namedArgs: Int
}

/// nil for any other program.
private func manager(_ proc: Proc) -> Manager? {
    let name = basename(proc.program)
    if name.wholeMatch(of: /bunx?|npm|npx|pnpm|yarn/) != nil {
        return Manager(name: name, rest: proc.rest, namedArgs: 1)
    }
    guard name == "node", let match = proc.rest.wholeMatch(of: /\ (\S+)(.*)/) else { return nil }
    // pnpm and yarn run as a node script: `node <path>/pnpm.cjs`, `node <path>/yarn-3.6.4.cjs`.
    guard let script = basename(String(match.1)).wholeMatch(of: /(pnpm|yarn|npm)(?:-cli|-[\d.]+)?(?:\.c?js)?/) else {
        return nil
    }
    return Manager(name: String(script.1), rest: String(match.2), namedArgs: 2)
}

/// The command as ps shows it, with a package manager named by its own name; nil for any other program.
private func managerCommand(_ proc: Proc) -> String? {
    manager(proc).map { $0.name + $0.rest }
}

/// ps drops quotes, so each of these was typed inside quotes, and the line would run another command.
private func needsQuotes(_ text: String) -> Bool {
    text.contains { "&|;<>$'\"`".contains($0) }
}

/// A word the shell reads as itself, or the word in single quotes.
private func shellWord(_ word: String) -> String {
    if !word.isEmpty, word.wholeMatch(of: /[A-Za-z0-9_@%+=:,.\/-]+/) != nil {
        return word
    }
    return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// The command from the process's exact arguments, each quoted as the shell needs; nil when they do not match ps's row, as when npm rewrote its title over them.
private func exactCommand(_ proc: Proc, _ argv: [String]) -> String? {
    guard argv.first == proc.program, argv.joined(separator: " ") == proc.program + proc.rest else { return nil }
    let (head, namedArgs) = manager(proc).map { ($0.name, $0.namedArgs) } ?? (shellWord(proc.program), 1)
    guard argv.count >= namedArgs else { return nil }
    return ([head] + argv.dropFirst(namedArgs).map(shellWord)).joined(separator: " ")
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
        let isManager = manager(proc) != nil
        if i > 0, !isManager, !isShell(proc) {
            break
        }
        if isManager {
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

/// argv: a process's exact arguments, or nil when they cannot be read.
func pickStartCommand(
    ps psText: String, comms commText: String, pid: Int, env: [String: String], argv: (Int) -> [String]?,
) -> Picked? {
    let chain = ancestors(parsePs(psText, commText), pid)
    guard let i = typedIndex(chain) else { return nil }
    let typed = chain[i]
    let command: String
    if let exact = argv(typed.pid).flatMap({ exactCommand(typed, $0) }) {
        command = exact
    } else {
        command = managerCommand(typed) ?? typed.program + typed.rest
        if needsQuotes(command) {
            return nil
        }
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

/// For macOS's own programs, called by their full path: they need nothing from the node's environment.
private func run(_ program: String, _ args: [String]) -> String? {
    ProgramCall(program, args, env: ProcessInfo.processInfo.environment, seconds: 2).runNow().succeeded
}

private func cwd(of pid: Int) -> String? {
    let out = run("/usr/sbin/lsof", ["-a", "-p", String(pid), "-d", "cwd", "-Fn"])
    return out?.split(separator: "\n").first { $0.hasPrefix("n") }.map { String($0.dropFirst()) }
}

/// A process's arguments as its exec received them (KERN_PROCARGS2): an int argc, the executable's path, NUL padding, then argc NUL-ended strings.
func parseProcArgs(_ bytes: [UInt8]) -> [String]? {
    guard bytes.count >= 4 else { return nil }
    let argc = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
    var i = 4
    while i < bytes.count, bytes[i] != 0 {
        i += 1
    }
    while i < bytes.count, bytes[i] == 0 {
        i += 1
    }
    var args: [String] = []
    while args.count < argc, i < bytes.count {
        let start = i
        while i < bytes.count, bytes[i] != 0 {
            i += 1
        }
        guard let arg = String(bytes: bytes[start ..< i], encoding: .utf8) else { return nil }
        args.append(arg)
        i += 1
    }
    return args.count == argc ? args : nil
}

/// nil for a process that is gone or that runs as another user.
func processArguments(pid: Int) -> [String]? {
    var argmax: Int32 = 0
    var argmaxSize = MemoryLayout<Int32>.size
    var argmaxMib: [Int32] = [CTL_KERN, KERN_ARGMAX]
    guard sysctl(&argmaxMib, 2, &argmax, &argmaxSize, nil, 0) == 0, argmax > 0 else { return nil }
    var bytes = [UInt8](repeating: 0, count: Int(argmax))
    var size = bytes.count
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, Int32(pid)]
    guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return nil }
    return parseProcArgs(Array(bytes.prefix(size)))
}

/// Runs ps and lsof, so it blocks: the caller runs it off the event loop. env: the npm values of the process.
func findStartCommand(pid: Int, env: [String: String]) -> StartCommand? {
    guard let table = run("/bin/ps", ["-ww", "-A", "-o", "pid=,ppid=,tpgid=,tty=,args="]),
          let comms = run("/bin/ps", ["-ww", "-A", "-o", "pid=,comm="]),
          let picked = pickStartCommand(ps: table, comms: comms, pid: pid, env: env, argv: processArguments),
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
