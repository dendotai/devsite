// The start command (#96): the line that started a dev server, found from a made-up process table in the shape `ps -ww -A -o pid=,ppid=,tpgid=,tty=,args=` prints on macOS.

import DevsiteNodeApi
@testable import DevsiteProjects
import Foundation
import Testing

private let root = "/Users/me/Projects/shop"
private let app = "\(root)/apps/web"
private let bun = "/Users/me/.bun/bin/bun"
private let vite = "\(app)/node_modules/.bin/vite"

/// One `ps` row; comm, the executable, is the first word of args unless given, and argv, the exact arguments, are the words of args unless given. The last row of a table is the dev server.
private struct Row {
    let pid: Int
    let ppid: Int
    let tpgid: Int
    let tty: String
    let args: String
    var comm: String?
    var argv: [String]?
}

private func ps(_ rows: [Row]) -> String {
    rows.map { "\($0.pid) \($0.ppid) \($0.tpgid) \($0.tty) \($0.args)" }.joined(separator: "\n")
}

private func comms(_ rows: [Row]) -> String {
    rows.map { "\($0.pid) \($0.comm ?? String($0.args.split(separator: " ")[0]))" }.joined(separator: "\n")
}

/// A Terminal window: login and the interactive shell, on ttys003; the job typed there is pid 20.
private func terminal(_ tpgid: Int = 20) -> [Row] {
    [
        Row(pid: 1, ppid: 0, tpgid: 0, tty: "??", args: "/sbin/launchd"),
        Row(
            pid: 9,
            ppid: 1,
            tpgid: 0,
            tty: "??",
            args: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
        ),
        Row(pid: 10, ppid: 9, tpgid: tpgid, tty: "ttys003", args: "login -pf me"),
        Row(pid: 11, ppid: 10, tpgid: tpgid, tty: "ttys003", args: "-zsh"),
    ]
}

/// A process on the Terminal window's tty.
private struct Job {
    let pid: Int
    let ppid: Int
    let args: String
    let comm: String?
    let argv: [String]?

    init(_ pid: Int, _ ppid: Int, _ args: String, comm: String? = nil, argv: [String]? = nil) {
        self.pid = pid
        self.ppid = ppid
        self.args = args
        self.comm = comm
        self.argv = argv
    }
}

private func onTty(_ jobs: [Job], tpgid: Int = 20) -> [Row] {
    terminal(tpgid) + jobs.map { Row(
        pid: $0.pid,
        ppid: $0.ppid,
        tpgid: tpgid,
        tty: "ttys003",
        args: $0.args,
        comm: $0.comm,
        argv: $0.argv,
    ) }
}

/// readable: false is a node that cannot read any process's arguments, so it has only ps's row.
private func pick(_ rows: [Row], _ env: [String: String] = [:], readable: Bool = true) -> Picked? {
    pickStartCommand(ps: ps(rows), comms: comms(rows), pid: rows[rows.count - 1].pid, env: env) { pid in
        guard readable, let row = rows.first(where: { $0.pid == pid }) else { return nil }
        return row.argv ?? row.args.split(separator: " ").map(String.init)
    }
}

/// An agent's shell, as Claude Code runs `cd apps/web && bun dev`: no terminal.
private let agent: [Row] = [
    Row(pid: 1, ppid: 0, tpgid: 0, tty: "??", args: "/sbin/launchd"),
    Row(pid: 5, ppid: 1, tpgid: 0, tty: "??", args: "/Users/me/.local/bin/claude"),
    Row(pid: 6, ppid: 5, tpgid: 0, tty: "??", args: "/bin/zsh -c cd apps/web && bun dev"),
]

private let rebuiltEnv = [
    "INIT_CWD": root,
    "npm_package_json": "\(app)/package.json",
    "npm_package_name": "web",
    "npm_lifecycle_event": "dev",
]

@Test func `bun dev typed in the app folder`() {
    let rows = onTty([Job(20, 11, "\(bun) dev"), Job(21, 20, "\(bun) \(vite)")])
    #expect(pick(rows) == Picked(pid: 20, command: "bun dev"))
}

@Test func `bun dev typed at the root, whose script filters to the app`() {
    let rows = onTty([
        Job(20, 11, "\(bun) dev"),
        Job(21, 20, "\(bun) run --filter web dev"),
        Job(22, 21, "\(bun) \(vite)"),
    ])
    #expect(pick(rows) == Picked(pid: 20, command: "bun dev"))
}

@Test func `bun run --filter web dev typed at the root`() {
    let rows = onTty([Job(20, 11, "\(bun) run --filter web dev"), Job(21, 20, "\(bun) \(vite)")])
    #expect(pick(rows) == Picked(pid: 20, command: "bun run --filter web dev"))
}

@Test func `npm run dev typed in the app folder: npm's title replaces its argv, and comm names node`() {
    let rows = onTty([
        Job(20, 11, "npm run dev", comm: "/opt/homebrew/bin/node"),
        Job(21, 20, "sh -c vite"),
        Job(22, 21, "node \(vite)"),
    ])
    let env = ["INIT_CWD": app, "npm_package_json": "\(app)/package.json"]
    #expect(pick(rows, env) == Picked(pid: 20, command: "npm run dev"))
}

@Test func `npm run dev -w web typed at the root: npm's title drops -w, so the command is rebuilt in INIT_CWD`() {
    let rows = onTty([Job(20, 11, "npm run dev"), Job(21, 20, "sh -c vite"), Job(22, 21, "node \(vite)")])
    #expect(pick(rows, rebuiltEnv) == Picked(pid: 20, command: "npm run dev -w web", cwd: root))
}

@Test func `a root npm script that delegates with -w: the top npm's title is what was typed`() {
    let rows = onTty([
        Job(20, 11, "npm run dev"),
        Job(21, 20, "sh -c npm run dev -w web"),
        Job(22, 21, "npm run dev"),
        Job(23, 22, "sh -c vite"),
        Job(24, 23, "node \(vite)"),
    ])
    #expect(pick(rows, rebuiltEnv) == Picked(pid: 20, command: "npm run dev"))
}

@Test(arguments: [
    ("pnpm dev", "node /opt/homebrew/bin/pnpm dev"),
    ("pnpm --filter web dev", "node /Users/me/Library/pnpm/pnpm.cjs --filter web dev"),
    ("pnpm -C apps/web dev", "node /opt/homebrew/bin/pnpm -C apps/web dev"),
    ("yarn dev", "node /opt/homebrew/bin/yarn dev"),
    ("yarn workspace web dev", "node /Users/me/.yarn/releases/yarn-3.6.4.cjs workspace web dev"),
])
func `the node script of a package manager is named as typed`(command: String, args: String) {
    let rows = onTty([Job(20, 11, args), Job(21, 20, "node \(vite)")])
    #expect(pick(rows) == Picked(pid: 20, command: command))
}

@Test func `node and bun running a file typed at the root: the dev server is the typed command`() {
    #expect(pick(onTty([Job(20, 11, "node apps/web/probe.mjs")])) == Picked(
        pid: 20,
        command: "node apps/web/probe.mjs",
    ))
    #expect(pick(onTty([Job(20, 11, "\(bun) apps/web/probe.mjs")])) == Picked(
        pid: 20,
        command: "bun apps/web/probe.mjs",
    ))
}

@Test func `a bun whose path holds a space is still named bun`() {
    let path = "/Users/me/Library/Application Support/bun/bun"
    let rows = onTty([Job(20, 11, "\(path) dev", comm: path), Job(21, 20, "node \(vite)")])
    #expect(pick(rows) == Picked(pid: 20, command: "bun dev"))
}

@Test func `an argument that ends in a package manager's name does not make the program one`() {
    let args = "node scripts/dev.mjs --cache ./tmp/bun"
    let rows = onTty([Job(20, 11, args, comm: "/opt/homebrew/bin/node")])
    #expect(pick(rows) == Picked(pid: 20, command: args))
    let agentRows = agent + [Row(pid: 7, ppid: 6, tpgid: 0, tty: "??", args: args, comm: "/opt/homebrew/bin/node")]
    #expect(pick(agentRows) == nil)
}

@Test func `an argument typed in quotes keeps them: a space, and a shell character`() {
    let title = onTty([
        Job(20, 11, "\(bun) dev --title my app", argv: [bun, "dev", "--title", "my app"]),
        Job(21, 20, "node \(vite)"),
    ])
    #expect(pick(title) == Picked(pid: 20, command: "bun dev --title 'my app'"))
    let muxa = onTty([
        Job(20, 11, "muxa cd apps/web && bun dev", argv: ["muxa", "cd apps/web && bun dev"]),
        Job(21, 20, "\(bun) dev"),
        Job(22, 21, "node \(vite)"),
    ])
    #expect(pick(muxa) == Picked(pid: 20, command: "muxa 'cd apps/web && bun dev'"))
    let quote = onTty([Job(20, 11, "node probe.mjs it's", argv: ["node", "probe.mjs", "it's"])])
    #expect(pick(quote) == Picked(pid: 20, command: "node probe.mjs 'it'\\''s'"))
}

@Test func `with no exact arguments, a line that held quotes has no command, as ps drops them`() {
    let rows = onTty([
        Job(20, 11, "muxa cd apps/web && bun dev"),
        Job(21, 20, "\(bun) dev"),
        Job(22, 21, "node \(vite)"),
    ])
    #expect(pick(rows, readable: false) == nil)
    #expect(pick(onTty([Job(20, 11, "\(bun) dev"), Job(21, 20, "node \(vite)")]), readable: false) == Picked(
        pid: 20,
        command: "bun dev",
    ))
}

@Test func `npm's title over its arguments does not match ps's row, so the title is the command`() {
    let rows = onTty([
        Job(20, 11, "npm run dev", comm: "/opt/homebrew/bin/node", argv: ["npm run dev", "", "", ""]),
        Job(21, 20, "sh -c vite"),
        Job(22, 21, "node \(vite)"),
    ])
    let env = ["INIT_CWD": app, "npm_package_json": "\(app)/package.json"]
    #expect(pick(rows, env) == Picked(pid: 20, command: "npm run dev"))
}

@Test func `the exact arguments of a bun whose path holds a space name it bun`() {
    let path = "/Users/me/Library/Application Support/bun/bun"
    let rows = onTty([Job(20, 11, "\(path) dev", comm: path, argv: [path, "dev"]), Job(21, 20, "node \(vite)")])
    #expect(pick(rows) == Picked(pid: 20, command: "bun dev"))
}

@Test func `KERN_PROCARGS2 bytes: argc, the executable's path, padding, then the arguments and the environment`() {
    var bytes: [UInt8] = withUnsafeBytes(of: Int32(3).littleEndian, Array.init)
    for text in ["/opt/homebrew/bin/node", "\0\0\0", "node", "probe.mjs", "my app", "HOME=/Users/me"] {
        bytes += Array(text.utf8) + (text.hasPrefix("\0") ? [] : [0])
    }
    #expect(parseProcArgs(bytes) == ["node", "probe.mjs", "my app"])
    #expect(parseProcArgs(Array(bytes.prefix(30))) == nil)
    #expect(parseProcArgs([1, 0]) == nil)
}

@Test func `muxa started by a root bun dev: the outer terminal's job is the command`() {
    let rows = onTty([Job(20, 11, "\(bun) dev"), Job(21, 20, "muxa")]) + [
        Row(pid: 30, ppid: 21, tpgid: 30, tty: "ttys010", args: "sh -c cd apps/web && bun dev"),
        Row(pid: 31, ppid: 30, tpgid: 30, tty: "ttys010", args: "\(bun) dev"),
        Row(pid: 32, ppid: 31, tpgid: 30, tty: "ttys010", args: "node \(vite)"),
    ]
    #expect(pick(rows) == Picked(pid: 20, command: "bun dev"))
}

@Test func `a job sent to the background: the shell holds the terminal, so the command is the shell's child`() {
    let rows = onTty([Job(20, 11, "\(bun) dev"), Job(21, 20, "node \(vite)")], tpgid: 11)
    #expect(pick(rows) == Picked(pid: 20, command: "bun dev"))
}

@Test func `no terminal: the topmost package-manager command below the first other program`() {
    let rows = agent + [
        Row(pid: 7, ppid: 6, tpgid: 0, tty: "??", args: "\(bun) dev"),
        Row(pid: 8, ppid: 7, tpgid: 0, tty: "??", args: "node \(vite)"),
    ]
    #expect(pick(rows) == Picked(pid: 7, command: "bun dev"))
}

@Test func `no terminal and no package manager: there is no command`() {
    #expect(pick(agent + [Row(pid: 7, ppid: 6, tpgid: 0, tty: "??", args: "node probe.mjs")]) == nil)
}

@Test func `a pid the process table does not hold: there is no command`() {
    #expect(pickStartCommand(ps: ps(terminal()), comms: comms(terminal()), pid: 999, env: [:]) { _ in nil } == nil)
}

@Test func `the line names the folder from the home as ~, and quotes a folder that holds a space`() {
    let shown = { (folder: String) in
        folder.hasPrefix("/Users/me") ? "~" + folder.dropFirst("/Users/me".count) : folder
    }
    #expect(startLine(of: StartCommand(cwd: root, command: "bun dev"), shown: shown) == "cd ~/Projects/shop && bun dev")
    #expect(
        startLine(of: StartCommand(cwd: "/Users/me/My Projects/shop", command: "bun dev"), shown: shown)
            == "cd ~/'My Projects/shop' && bun dev",
    )
    #expect(
        startLine(of: StartCommand(cwd: "/Volumes/it's here", command: "bun dev"), shown: shown)
            == "cd '/Volumes/it'\\''s here' && bun dev",
    )
}

@Test func `the node reads this test process's own exact arguments`() {
    #expect(processArguments(pid: Int(ProcessInfo.processInfo.processIdentifier)) == CommandLine.arguments)
}
