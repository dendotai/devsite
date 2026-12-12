// `devsite doctor` scenarios for the devsite node and the other machines' nodes: the built program run over a scratch machine (Tests/DevsiteSetupTests/Machine.swift).
import Foundation
import Testing

private let tick = "✓"

@Test func `no node: the node check is red first, with init and the node's log as the fix`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    let result = machine.run()
    let nodeAt = try #require(result.stdout.range(of: "✗ the devsite node answers on 127.0.0.1:47380 — no answer"))
    let setupAt = try #require(result.stdout.range(of: "Setup"))
    #expect(nodeAt.lowerBound < setupAt.lowerBound)
    #expect(result.stdout.contains(
        "fix: run `bunx devsite init`; the devsite node's log is \(machine.home)/Library/Logs/devsite/node.log",
    ))
    #expect(result.stdout.contains(
        "– the served certificate chains to the CA in Caddy's storage — the devsite node does not answer",
    ))
    #expect(result.status == 1)
}

@Test func `a node that does not run from devsite.app is red, with init as the fix`() throws {
    let machine = Machine()
    machine.removeApp()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains(
        """
        ✗ the devsite node runs from devsite.app, signed by devsite — it runs from \(machine.nodeProgram)\n      fix: \
        run `bunx devsite init`
        """,
    ))
    #expect(result.stdout.contains("devsite.app: \(machine.systemRoot)/Applications/devsite.app (not installed)"))
    #expect(result.status == 1)
}

@Test func `an app that devsite's Team ID did not sign is red, with init as the fix`() throws {
    let machine = Machine()
    machine.fake("codesign", "exit 3")
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    let result = machine.run()
    #expect(result.stdout.contains(
        """
        ✗ the devsite node runs from devsite.app, signed by devsite — \(machine.systemRoot)/Applications/devsite.app \
        is not signed by devsite's Team ID\n      fix: run `bunx devsite init`
        """,
    ))
    #expect(result.status == 1)
}

@Test func `a macOS firewall that blocks the node's runtime is red, with init as the fix`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(status: ["answersOnTailnet": false])
    machine.fake("/usr/libexec/ApplicationFirewall/socketfilterfw", """
    case "$1" in
    --getglobalstate) echo 'Firewall is enabled. (State = 1)' ;;
    *) echo "Incoming connection to $2 is blocked " ;;
    esac
    """)
    let result = machine.run()
    #expect(result.stdout.contains(
        "✗ the macOS firewall lets other machines reach the devsite node — it blocks \(machine.nodeProgram)",
    ))
    #expect(result.stdout.contains("fix: run `bunx devsite init`"))
    #expect(result.status == 1)
}

@Test func `a node that answers on its Tailscale IP gets no firewall check`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(status: ["answersOnTailnet": true])
    machine.fake("/usr/libexec/ApplicationFirewall/socketfilterfw", "echo 'Firewall is enabled. (State = 1)'")
    let result = machine.run()
    #expect(!result.stdout.contains("the macOS firewall"))
    #expect(!result.programs.contains("/usr/libexec/ApplicationFirewall/socketfilterfw"))
}

@Test func `a project whose devsite is newer than the node: red, with init in that project's folder`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(projects: ["shop": ["folder": "/Users/me/Projects/shop", "devsiteVersion": "99.0.0"]])
    let result = machine.run()
    #expect(result.stdout.contains("✗ no project runs a devsite newer than the devsite node — shop runs 99.0.0"))
    #expect(result.stdout.contains(
        "fix: the devsite node updates itself; run `bunx devsite init` in /Users/me/Projects/shop to update it at once",
    ))
    #expect(result.status == 1)
}

// MARK: - The other machines' nodes

/// This machine's node, listening for other machines on 127.0.0.1:52000, reached Mac mini at 100.64.0.2 with this answer.
private func doctorWithOtherMachine(_ peer: [String: Any], status: [String: Any] = [:]) throws -> Run {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    var fields: [String: Any] = ["tailnetListeners": [["address": "127.0.0.1:52000"]], "tailnetName": "MacBook Pro"]
    fields.merge(status) { $1 }
    try machine.nodeAnswers(
        status: fields,
        peers: [["machine": "Mac mini", "ip": "100.64.0.2", "port": 52000].merging(peer) { $1 }],
    )
    return machine.run()
}

@Test func `a machine whose node runs an older protocol is red, with update devsite on that machine`() throws {
    let result = try doctorWithOtherMachine(["state": "other-protocol", "protocol": 0])
    #expect(result.stdout
        .contains("✗ the devsite node on Mac mini speaks this node's protocol — it speaks protocol 0, this node 1"))
    #expect(result.stdout.contains("fix: update devsite on Mac mini"))
    #expect(result.status == 1)
}

@Test func `a machine whose node runs a newer protocol is red, with update devsite on this machine`() throws {
    let result = try doctorWithOtherMachine(["state": "other-protocol", "protocol": 2])
    #expect(result.stdout
        .contains("✗ the devsite node on Mac mini speaks this node's protocol — it speaks protocol 2, this node 1"))
    #expect(result.stdout.contains("fix: update devsite on this machine: run `bunx devsite init`"))
}

@Test func `a machine whose node speaks this node's protocol is green`() throws {
    let result = try doctorWithOtherMachine(["state": "same-protocol"])
    #expect(result.stdout.contains("Other machines"))
    #expect(result.stdout
        .contains("\(tick) the devsite node on Mac mini speaks this node's protocol — reached on port 52000"))
    #expect(result.stdout.contains("\(tick) the devsite node listens for other machines on 127.0.0.1:52000"))
    #expect(result.status == 0)
}

@Test func `a machine whose node is refused or times out gets no check`() throws {
    for state in ["refused", "timeout"] {
        let result = try doctorWithOtherMachine(["state": state])
        #expect(!result.stdout.contains("Other machines"))
        #expect(result.status == 0)
    }
}

@Test func `a machine where another program holds the peer port is red, with the doctor run there`() throws {
    let result = try doctorWithOtherMachine(["state": "not-a-node"])
    #expect(result.stdout.contains(
        "✗ the devsite node on Mac mini answers on port 52000 — another program answers there",
    ))
    #expect(result.stdout.contains("fix: run `bunx devsite doctor` on Mac mini: it names the program"))
}

@Test func `a machine that is up while no call reaches its node is red, with the firewall and access rules as the fix`(
) throws {
    let result = try doctorWithOtherMachine(["state": "blocked"])
    #expect(result.stdout
        .contains(
            "✗ the devsite node on Mac mini answers on port 52000 — Mac mini is up, but no call reaches its node",
        ))
    #expect(result.stdout.contains(
        """
        fix: a firewall or a Tailscale access rule blocks the port: run `bunx devsite doctor` on Mac mini, which names \
        a macOS firewall block, or allow TCP ports 52000-52004 between your machines in Tailscale's access rules
        """,
    ))
}

@Test func `a machine no call reaches on the port its node told names that port in the access rules fix`() throws {
    let result = try doctorWithOtherMachine(["state": "blocked", "port": 52011])
    #expect(result.stdout.contains("allow TCP ports 52000-52004 and 52011 between your machines"))
}

@Test func `a machine whose node refuses this machine's calls is red, with one Tailscale user as the fix`() throws {
    let result = try doctorWithOtherMachine(["state": "denied"])
    #expect(result.stdout.contains(
        """
        ✗ the devsite node on Mac mini accepts this machine's calls — its Tailscale names another user for this \
        machine
        """,
    ))
    #expect(result.stdout.contains("fix: log in both machines to one Tailscale user"))
}

@Test func `a peer port another program holds on this machine is red, naming that program`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    let listener: [String: Any] = ["address": "[::1]:52000", "error": "EADDRINUSE", "fallback": "[::1]:52001"]
    try machine.nodeAnswers(status: ["tailnetListeners": [listener]])
    machine.fake("lsof", "printf 'p4242\\ncsyncthing\\n'")
    let result = machine.run()
    #expect(result.stdout.contains(
        """
        ✗ the devsite node listens for other machines on [::1]:52000 — syncthing (pid 4242) holds the port; the other \
        machines reach the node on [::1]:52001 meanwhile
        """,
    ))
    #expect(result.stdout.contains("fix: stop syncthing; the devsite node takes the port within 10 s"))
    #expect(result.calls.contains("lsof -nP -iTCP:52000 -sTCP:LISTEN -Fpc"))
    #expect(result.status == 1)
}

@Test func `a peer port whose listen failed with no program named: red, with lsof as the fix`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(status: ["tailnetListeners": [["address": "127.0.0.1:52000", "error": "EACCES"]]])
    let result = machine.run()
    #expect(result.stdout
        .contains("✗ the devsite node listens for other machines on 127.0.0.1:52000 — the listen failed (EACCES)"))
    #expect(result.stdout.contains(
        """
        fix: `lsof -nP -iTCP:52000 -sTCP:LISTEN` names the program that holds the port; stop it, and the devsite node \
        takes the port within 10 s
        """,
    ))
}

@Test func `with every port taken here and another program at the peer's ports, the fix is the init with this port`(
) throws {
    let listener: [String: Any] = ["address": "127.0.0.1:52000", "error": "EADDRINUSE", "fallback": "127.0.0.1:61234"]
    let result = try doctorWithOtherMachine(
        ["state": "not-a-node", "programOnUpMachine": true], status: ["tailnetListeners": [listener]],
    )
    #expect(result.stdout.contains(
        "✗ the devsite node on Mac mini answers on port 52000 — another program answers there",
    ))
    #expect(result.stdout.contains(
        """
        fix: another program holds ports 52000-52004 on this machine too, so the devsite node listens on port 61234: \
        run `bunx devsite init --peer-port 'MacBook Pro=61234'` on Mac mini
        """,
    ))
}

@Test func `with a free peer port here, another program at an up machine's ports keeps the doctor run there as the fix`(
) throws {
    let result = try doctorWithOtherMachine(["state": "not-a-node", "programOnUpMachine": true])
    #expect(result.stdout.contains("fix: run `bunx devsite doctor` on Mac mini: it names the program"))
    #expect(!result.stdout.contains("--peer-port"))
}

@Test func `with every port taken on this machine, a machine that gives no pong keeps the doctor run there as the fix`(
) throws {
    let listener: [String: Any] = ["address": "127.0.0.1:52000", "error": "EADDRINUSE", "fallback": "127.0.0.1:61234"]
    let result = try doctorWithOtherMachine(["state": "not-a-node"], status: ["tailnetListeners": [listener]])
    #expect(result.stdout.contains("fix: run `bunx devsite doctor` on Mac mini: it names the program"))
    #expect(!result.stdout.contains("--peer-port"))
}

@Test func `a devsite 2.0 node names each machine by its mac key: doctor names that machine`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(peers: [["mac": "Mac mini", "ip": "100.64.0.2", "state": "same-protocol"]])
    let result = machine.run()
    #expect(result.stdout
        .contains("✓ the devsite node on Mac mini speaks this node's protocol — reached on port 47380"))
}

@Test func `a peer entry the client cannot read drops only itself, and an unknown state reads as other-protocol`(
) throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(peers: [
        ["ip": "100.64.0.9", "state": "same-protocol"],
        ["machine": "Mac mini", "ip": "100.64.0.2", "state": "same-protocol"],
        ["machine": "iMac", "ip": "100.64.0.3", "state": "a-state-from-later", "protocol": 2],
    ])
    let result = machine.run()
    #expect(result.stdout.contains("\(tick) the devsite node on Mac mini speaks this node's protocol"))
    #expect(result.stdout
        .contains("✗ the devsite node on iMac speaks this node's protocol — it speaks protocol 2, this node 1"))
}

// MARK: - The real devsite node

/// The built program's `devsite node` on a port the OS gives, with stand-ins for Tailscale (no tailnet), the Keychain (no secret), and the sleep listener, and closed ports for everything else it calls.
private func startRealNode(_ machine: Machine) throws -> (process: Process, url: String) {
    let standIns = "\(machine.dir)/node-stand-ins"
    for (name, script) in [
        ("tailscale", "exit 1"),
        ("security", "exit 1"),
        ("sleep-listener", "while kill -0 \"$PPID\" 2>/dev/null; do sleep 0.1; done"),
    ] {
        write("#!/bin/sh\n\(script)\n", to: "\(standIns)/\(name)")
        chmod("\(standIns)/\(name)", 0o755)
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: devsiteProgram)
    process.arguments = ["node", "--port", "0"]
    process.environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "DEVSITE_USER_HOME": machine.home,
        "DEVSITE_TAILSCALE": "\(standIns)/tailscale",
        "DEVSITE_SECURITY": "\(standIns)/security",
        "DEVSITE_SLEEP_LISTENER": "\(standIns)/sleep-listener",
        "DEVSITE_TAILSCALE_API": closedUrl,
        "DEVSITE_DNSMASQ_AT": "127.0.0.1:9",
        "DEVSITE_CADDY_AT": "127.0.0.1:9",
    ]
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    var first = Data()
    while !first.contains(UInt8(ascii: "\n")) {
        let chunk = out.fileHandleForReading.availableData
        guard !chunk.isEmpty else { break }
        first.append(chunk)
    }
    // The node logs to stdout after its first line; a pipe nobody reads fills up and holds the node, its stop included.
    out.fileHandleForReading.readabilityHandler = { _ = $0.availableData }
    let line = String(bytes: first, encoding: .utf8) ?? ""
    let address = try #require(line.firstMatch(of: /devsite node: listening on (127\.0\.0\.1:\d+)/)?.1)
    return (process, "http://\(address)")
}

@Test func `doctor reads the real devsite node's status and peers`() async throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    let node = try startRealNode(machine)
    defer { stop(node.process) }
    var register = try URLRequest(url: #require(URL(string: "\(node.url)/projects/web")))
    register.httpMethod = "PUT"
    register.httpBody = Data(json(["port": 1, "folder": "\(machine.repo)/apps/web"]).utf8)
    let (_, response) = try await URLSession.shared.data(for: register)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    machine.env["DEVSITE_NODE"] = node.url
    let result = machine.run()
    #expect(result.stdout.contains(
        "\(tick) the devsite node answers on 127.0.0.1:47380 — devsite 0.0.0, pid \(node.process.processIdentifier)",
    ))
    #expect(result.stdout.contains("\(tick) web is used by this repo only"))
}

/// Stops the node within 5 s. waitUntilExit runs the calling thread's run loop, which an async test on the main executor can leave waiting after the exit.
private func stop(_ process: Process) {
    process.terminate()
    let deadline = Date().addingTimeInterval(5)
    while process.isRunning, Date() < deadline {
        usleep(10000)
    }
    if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
    }
}
