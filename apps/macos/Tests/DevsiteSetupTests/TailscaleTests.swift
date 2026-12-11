// `devsite doctor`'s Tailscale and dnsmasq checks (ADR 0003, #110): this machine's Tailscale IP, the split DNS route, the OAuth client secret, devsite's dnsmasq, and this machine's own lookup.
import Foundation
import Testing

private let ip = "100.64.0.1"
private let oldIp = "100.64.0.9"
private let otherIp = "100.90.7.7"
private let routeLabel = "the Tailscale split DNS route for .internal points to a machine whose node answers"
private let secretLabel = """
the login Keychain holds the Tailscale OAuth client secret, so the devsite node can write the split DNS route
"""

/// What Tailscale, dig, and macOS's resolver answer. route: the nameservers of the `internal` route, nil when `tailscale dns status` fails. dig: what dnsmasq on the Tailscale IP answers, an address or a status, nil for no reply. resolver: the address macOS's resolver gives, nil for none.
private struct Net {
    var backend = "Running"
    var route: [String]? = [ip]
    var acceptDns = true
    var dig: String? = ip
    var resolver: String? = ip
    var devices = ""
    /// Where the Tailscale CLI sits: on PATH, or inside the app as the App Store's Tailscale puts it.
    var onPath = false
}

private func dnsStatus(_ net: Net) -> String {
    guard let route = net.route else { return "exit 1" }
    let lines = [
        "=== 'Use Tailscale DNS' status ===", "", "Tailscale DNS: \(net.acceptDns ? "enabled" : "disabled").", "",
        "=== MagicDNS configuration ===", "", "Split DNS Routes:",
    ] + route.map { "  - internal                       -> \($0)" } + [
        "  - ts.net.                        -> 199.247.155.53", "", "Search Domains:", "  - example.ts.net", "",
    ]
    return "/bin/cat <<'DNS'\n\(lines.joined(separator: "\n"))\nDNS"
}

private extension Machine {
    func tailnet(_ net: Net) {
        let status = json([
            "BackendState": net.backend,
            "Self": ["TailscaleIPs": net.backend == "NeedsLogin" ? [] : [ip, "fd7a::1"]],
        ])
        let script = """
        case "$1 $2" in
        "status --json") echo '\(status)' ;;
        "dns status") \(dnsStatus(net))
          ;;
        "status ") printf '\(net.devices)' ;;
        esac
        """
        fake(net.onPath ? "tailscale" : "/Applications/Tailscale.app/Contents/MacOS/Tailscale", script)
        if let answer = net.dig {
            let address = answer.wholeMatch(of: /[\d.]+/) != nil
            fake("dig", """
            echo ';; ->>HEADER<<- opcode: QUERY, status: \(address ? "NOERROR" : answer), id: 1'
            echo ';devsite-check.internal.\t\tIN\tA'
            \(address ? "printf 'devsite-check.internal.\\t0\\tIN\\tA\\t\(answer)\\n'" : "")
            """)
        } else {
            fake("dig", "echo ';; connection timed out; no servers could be reached'; exit 9")
        }
        fake("dscacheutil", net.resolver.map { "printf 'name: x\\nip_address: \($0)\\n\\n'" } ?? "exit 0")
    }

    /// devsite's dnsmasq config as the setup writes it for `listen`.
    func dnsmasqConfig(listen: String) {
        write(
            "listen-address=\(listen)\naddress=/internal/\(listen)\n",
            to: "\(systemRoot)/Library/Application Support/devsite/dnsmasq.conf",
        )
    }
}

private func doctor(_ net: Net?, config: String? = ip, setUp: (Machine) -> Void = { _ in }) throws -> (Machine, Run) {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    if let net {
        machine.tailnet(net)
    }
    if let config {
        machine.dnsmasqConfig(listen: config)
    }
    setUp(machine)
    return (machine, machine.run())
}

@Test func `no Tailscale: doctor has no Tailscale or dnsmasq checks`() throws {
    let (_, result) = try doctor(nil, config: nil)
    #expect(result.stdout.contains("dnsmasq: none, Tailscale is not on this machine"))
    #expect(!result.stdout.contains("dnsmasq on the Tailscale IP"))
    #expect(!result.stdout.contains("Tailscale is up"))
    #expect(!result.programs.contains("dig"))
    #expect(result.status == 0)
}

@Test func `a Tailscale that gives no IP: the dnsmasq check is skipped`() throws {
    let (_, result) = try doctor(nil, config: nil) { $0.fake("tailscale", "exit 1") }
    #expect(result.stdout.contains("dnsmasq: none, Tailscale is down (no IP)"))
    #expect(result.stdout.contains(
        "– dnsmasq on the Tailscale IP answers .internal with it — Tailscale is down (no IP)",
    ))
    #expect(result.stdout.contains("✗ Tailscale is up — Tailscale is down (no IP)"))
    #expect(result.stdout.contains("fix: start Tailscale and log in"))
    #expect(result.stdout.contains("– \(routeLabel) — Tailscale is down"))
    #expect(result.status == 1)
}

@Test func `a fresh install: doctor is red with init as the fix`() throws {
    let (machine, result) = try doctor(Net(dig: nil, resolver: nil), config: nil)
    let conf = "\(machine.systemRoot)/Library/Application Support/devsite/dnsmasq.conf"
    #expect(result.stdout.contains("dnsmasq: devsite's config \(conf) is not written; the Tailscale IP is \(ip)"))
    #expect(result.stdout.contains("✗ dnsmasq on the Tailscale IP (\(ip)) answers .internal with it — no answer"))
    #expect(result.stdout.contains("fix: run `bunx devsite init`"))
    // The machine asks through the split DNS route, which reaches the dnsmasq that does not answer yet: macOS's resolver would wait about a minute for it.
    #expect(result.stdout.contains("– this machine resolves .internal to \(ip) — nothing answers on \(ip) yet"))
    #expect(result.calls.contains("dig @\(ip) +time=1 +tries=1 devsite-check.internal A"))
    #expect(!result.programs.contains("dscacheutil"))
    #expect(result.status == 1)
}

@Test func `a set-up machine: doctor is green`() throws {
    let (machine, result) = try doctor(Net())
    let conf = "\(machine.systemRoot)/Library/Application Support/devsite/dnsmasq.conf"
    #expect(result.stdout.contains("dnsmasq: devsite's config \(conf), listens on \(ip)"))
    #expect(result.stdout.contains("✓ dnsmasq on the Tailscale IP (\(ip)) answers .internal with it"))
    #expect(result.stdout.contains("✓ this machine resolves .internal to \(ip)"))
    #expect(result.stdout.contains("✓ Tailscale is up, with IP \(ip)"))
    #expect(result.stdout.contains("✓ \(routeLabel) (this machine, \(ip))"))
    #expect(result.stdout.contains("✓ \(secretLabel)"))
    #expect(result.calls.contains("/Applications/Tailscale.app/Contents/MacOS/Tailscale dns status"))
    #expect(result.stdout.contains("Every check is green."))
    #expect(result.status == 0)
}

@Test func `a tailscale on PATH: its IP is used, and the app's CLI is not asked`() throws {
    let (_, result) = try doctor(Net(onPath: true))
    #expect(result.stdout.contains("✓ dnsmasq on the Tailscale IP (\(ip)) answers .internal with it"))
    #expect(result.calls.contains("tailscale status --json"))
    #expect(!result.calls.contains { $0.hasPrefix("/Applications/Tailscale.app") })
}

@Test func `the route and dnsmasq work but this machine's lookup fails: the fix names its resolver, not Tailscale`(
) throws {
    let (_, result) = try doctor(Net(resolver: nil))
    #expect(result.stdout.contains("✓ \(routeLabel) (this machine, \(ip))"))
    #expect(result.stdout.contains("✗ this machine resolves .internal to \(ip) — no answer"))
    #expect(result.stdout.contains(
        """
        fix: the split DNS route and dnsmasq both work, so this machine answers .internal another way: delete an \
        /etc/resolver/internal file, or run `sudo killall -HUP mDNSResponder` to drop an earlier failed lookup
        """,
    ))
    #expect(!result.stdout.contains("see the Tailscale checks"))

    let (_, off) = try doctor(Net(acceptDns: false, resolver: nil))
    #expect(off.stdout.contains(
        """
        fix: Use Tailscale DNS is off, so this machine sends no lookup through the split DNS route: run `tailscale set \
        --accept-dns=true`
        """,
    ))
}

@Test func `a changed Tailscale IP: doctor names the old IP`() throws {
    let (machine, result) = try doctor(Net(dig: nil, resolver: nil), config: oldIp)
    let conf = "\(machine.systemRoot)/Library/Application Support/devsite/dnsmasq.conf"
    #expect(result.stdout.contains("dnsmasq: devsite's config \(conf), listens on \(oldIp)"))
    #expect(result.stdout.contains(
        """
        ✗ dnsmasq on the Tailscale IP (\(ip)) answers .internal with it — no answer: devsite's config names \(oldIp), \
        the Tailscale IP before it changed
        """,
    ))
    #expect(result.status == 1)
}

@Test func `a user dnsmasq answers .internal with the Tailscale IP: doctor is green`() throws {
    let (_, result) = try doctor(Net(), config: nil)
    #expect(result.stdout.contains("✓ dnsmasq on the Tailscale IP (\(ip)) answers .internal with it"))
    #expect(result.status == 0)
}

@Test func `a user dnsmasq answers .internal with another IP: doctor names the fix in the user's dnsmasq`() throws {
    let (_, result) = try doctor(Net(dig: "127.0.0.1", resolver: "127.0.0.1"), config: nil)
    #expect(result.stdout.contains(
        """
        ✗ dnsmasq on the Tailscale IP (\(ip)) answers .internal with it — answers 127.0.0.1, from a DNS server that is \
        not devsite's
        """,
    ))
    #expect(result.stdout.contains(
        "fix: if it is your own dnsmasq, make it answer `address=/internal/\(ip)`, or stop it listening on \(ip)",
    ))
    #expect(result.stdout.contains("✗ this machine resolves .internal to \(ip) — resolves to 127.0.0.1"))
    #expect(result.status == 1)
}

@Test func `a user dnsmasq answers .internal with NXDOMAIN: doctor names the fix in the user's dnsmasq`() throws {
    let (_, result) = try doctor(Net(dig: "NXDOMAIN", resolver: nil), config: nil)
    #expect(result.stdout.contains(
        """
        ✗ dnsmasq on the Tailscale IP (\(ip)) answers .internal with it — answers NXDOMAIN, from a DNS server that is \
        not devsite's
        """,
    ))
    #expect(result.stdout.contains(
        "✗ this machine resolves .internal to \(ip) — no answer\n      fix: see the dnsmasq check above\n",
    ))
    #expect(result.status == 1)
}

@Test func `no Homebrew and nothing answers: doctor names Homebrew as the fix`() throws {
    let (_, result) = try doctor(Net(dig: nil, resolver: nil), config: nil) {
        $0.env["DEVSITE_BREW_PREFIX"] = ""
        $0.fake("brew", "exit 1")
    }
    #expect(result.stdout.contains(
        """
        ✗ dnsmasq on the Tailscale IP (\(ip)) answers .internal with it — no answer, and devsite finds dnsmasq through \
        Homebrew, which is not on this machine
        """,
    ))
    #expect(result.stdout.contains("fix: install Homebrew, then run `bunx devsite init`"))
    #expect(result.status == 1)
}

@Test func `dnsmasq.run is manual: doctor names what must be true`() throws {
    let (_, result) = try doctor(Net(dig: nil, resolver: nil), config: nil) {
        $0.settings(["dnsmasq": ["run": "manual"]])
    }
    #expect(result.stdout.contains("✗ dnsmasq on the Tailscale IP (\(ip)) answers .internal with it — no answer"))
    #expect(result.stdout.contains(
        """
        fix: make a DNS server on \(ip):53 answer .internal with \(ip); dnsmasq.run is manual in your devsite \
        settings, so init runs no dnsmasq\n
        """,
    ))
    #expect(result.status == 1)
}

@Test func `no secret in the login Keychain: doctor is red with init as the fix`() throws {
    let (_, result) = try doctor(Net(route: [])) { $0.fake(
        "security",
        "[ \"$1\" = find-generic-password ] && exit 44\nexit 0",
    ) }
    #expect(result.stdout.contains("✗ \(secretLabel) — no secret"))
    #expect(result.stdout.contains(
        "fix: run `bunx devsite init`. It asks for a Tailscale OAuth client secret and tells you where to create one.",
    ))
    #expect(result.stdout.contains("✗ \(routeLabel) — no route"))
    #expect(result.stdout.contains(
        """
        fix: the devsite node writes the route once the login Keychain holds the OAuth client secret: see the check \
        above
        """,
    ))
    #expect(result.status == 1)
}

@Test func `a secret stored before devsite.app stored it: doctor is red with init as the fix`() throws {
    let (_, result) = try doctor(Net(route: [])) { $0.fake("security", "exit 0") }
    #expect(result.stdout.contains(
        "✗ \(secretLabel) — stored the old way: the node cannot read it, and any program can",
    ))
    #expect(result.stdout.contains(
        "fix: run `bunx devsite init`. It stores the secret again, so only devsite.app reads it with no prompt.",
    ))
    #expect(result.status == 1)
}

@Test func `a secret and no route: doctor names the node's log`() throws {
    let (machine, result) = try doctor(Net(route: []))
    #expect(result.stdout.contains("✗ \(routeLabel) — no route"))
    #expect(result.stdout.contains(
        """
        fix: the devsite node writes the route within 10 s; its log says why it has not: \
        \(machine.home)/Library/Logs/devsite/node.log
        """,
    ))
}

@Test func `the route names another machine whose node answers: doctor is green here and resolves .internal to it`(
) throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers(peers: [["machine": "Mac mini", "ip": otherIp, "port": 47380, "state": "same-protocol"]])
    machine.tailnet(Net(route: [otherIp], resolver: otherIp))
    machine.dnsmasqConfig(listen: ip)
    let result = machine.run()
    #expect(result.stdout.contains("✓ \(routeLabel) (Mac mini, \(otherIp))"))
    #expect(result.stdout.contains("✓ this machine resolves .internal to \(otherIp)"))
    #expect(result.status == 0)
}

@Test func `the route names a machine whose node does not answer: doctor is red and names where the node logs why`(
) throws {
    let devices = "\(ip)  this-machine  dev@  macOS  -\\n\(otherIp)  other-machine  dev@  macOS  -\\n"
    let (_, result) = try doctor(Net(route: [otherIp], resolver: nil, devices: devices))
    #expect(result.stdout.contains("✗ \(routeLabel) — it points to \(otherIp), the Tailscale IP of other-machine"))
    #expect(result.stdout.contains(
        """
        fix: the devsite node takes the route over about 6 s after the machine it names stops answering; its log says \
        why it has not:
        """,
    ))
    #expect(result.status == 1)
}

@Test func `tailscale dns status gives no answer: doctor names the Tailscale update`() throws {
    let (_, result) = try doctor(Net(route: nil))
    #expect(result.stdout.contains("— `tailscale dns status` gave no answer"))
    #expect(result.stdout.contains("fix: update Tailscale, so `tailscale dns status` lists the split DNS routes"))
    #expect(result.status == 1)
}

@Test func `the machine's lookup gets a time limit, so a split DNS route to a machine that is off cannot stall doctor`(
) throws {
    let started = Date()
    let (_, result) = try doctor(Net()) { $0.fake("dscacheutil", "exec /bin/sleep 20") }
    // Below the stand-in's 20 s with room for a full parallel test run, where doctor alone took over 10 s.
    #expect(Date().timeIntervalSince(started) < 15)
    #expect(result.stdout.contains("✗ this machine resolves .internal to \(ip) — no answer"))
}

@Test func `a Tailscale that is switched off but still reports its IP: doctor reads it as switched off`() throws {
    let (_, result) = try doctor(Net(backend: "Stopped", dig: nil, resolver: nil))
    #expect(result.stdout.contains("✗ Tailscale is up — Tailscale is switched off"))
    #expect(result.stdout.contains("fix: switch Tailscale on in its menu, or run `tailscale up`"))
    #expect(result.stdout.contains("dnsmasq: none, Tailscale is switched off"))
    #expect(!result.stdout.contains("✗ dnsmasq on the Tailscale IP"))
    #expect(!result.programs.contains("dscacheutil"))
}

@Test func `a Tailscale that waits for a login: doctor reads it as needing a login`() throws {
    let (_, result) = try doctor(Net(backend: "NeedsLogin"))
    #expect(result.stdout.contains("✗ Tailscale is up — Tailscale needs a login"))
    #expect(result.stdout.contains("fix: log in to Tailscale"))
    #expect(result.stdout.contains("dnsmasq: none, Tailscale needs a login"))
}
