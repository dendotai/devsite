// devsite's own dnsmasq (ADR 0003), as `doctor` reads it: one root dnsmasq under devsite's LaunchDaemon, listening on this machine's Tailscale IP only and answering `.internal` with that IP, so the phone resolves dev URLs through Tailscale split DNS. A dnsmasq the user runs is never changed, and no /etc/resolver file is written.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps
import Foundation

/// devsite's root-owned dnsmasq files.
struct DnsmasqPaths {
    let conf: String
    let watcher: String
    let plist: String

    /// The root-owned directory that holds the conf and the watcher.
    var rootDir: String {
        (conf as NSString).deletingLastPathComponent
    }

    /// The paths the watcher added to the macOS firewall's list, one per line, for `uninstall` to remove.
    var firewallAdded: String {
        "\(rootDir)/dnsmasq-firewall-added"
    }
}

/// binary: Homebrew's dnsmasq, nil with no Homebrew on this machine. confNow: devsite's config as it is on disk. staleIp: the listen address of that config, when it names another IP.
struct Dnsmasq {
    let ip: String
    let binary: String?
    let paths: DnsmasqPaths
    let confNow: String?
    let staleIp: String?
}

/// With no Tailscale IP, devsite runs no dnsmasq: a machine with no Tailscale gets no checks, a stopped Tailscale one skipped check.
struct DnsmasqProbe {
    let tailscale: TailscaleIp
    let dnsmasq: Dnsmasq?
    let checks: [Check]
}

extension CheckId {
    static let dnsmasqAnswer = CheckId("dnsmasq-answer")
    static let dnsmasqFirewall = CheckId("dnsmasq-firewall")
    static let dnsmasqFiles = CheckId("dnsmasq-files")
    static let dnsmasqResolver = CheckId("dnsmasq-resolver")
}

extension Set<CheckId> {
    /// What the step that writes and starts devsite's dnsmasq changes.
    static let dnsmasqRun: Set = [.dnsmasqAnswer, .dnsmasqFirewall, .dnsmasqFiles]
}

extension Context {
    var dnsmasqPaths: DnsmasqPaths {
        let dir = dnsmasqDir(env)
        return DnsmasqPaths(
            conf: dnsmasqConf(env),
            watcher: "\(dir)/dnsmasq-watcher.zsh",
            plist: systemPath("Library", "LaunchDaemons", "ai.den.devsite.dnsmasq.plist"),
        )
    }

    private func findDnsmasq(_ ip: String) -> Dnsmasq {
        let paths = dnsmasqPaths
        let confNow = readText(paths.conf)
        let listen = confNow?.firstMatch(of: /^listen-address=(.+)$/.anchorsMatchLineEndings())?.1
            .trimmingCharacters(in: .whitespaces)
        return Dnsmasq(
            ip: ip,
            binary: brewPrefix().map { "\($0)/opt/dnsmasq/sbin/dnsmasq" },
            paths: paths,
            confNow: confNow,
            staleIp: listen.flatMap { $0 == ip ? nil : $0 },
        )
    }

    /// What answers on the Tailscale IP: an A record, the status of a reply with none (NXDOMAIN, REFUSED), or nil when no server replies.
    func digAnswer(_ ip: String) -> String? {
        let dig = exec("dig", ["@\(ip)", "+time=1", "+tries=1", probeName, "A"], seconds: TimeLimit.read)
        if let address = dig.out.firstMatch(of: /^\S+\s+\d+\s+IN\s+A\s+(\S+)$/.anchorsMatchLineEndings())?.1 {
            return String(address)
        }
        guard let status = dig.out.firstMatch(of: /status: (\w+)/).map({ String($0.1) }) else { return nil }
        return status == "NOERROR" ? "no address" : status
    }

    /// dscacheutil asks macOS's resolver, the path every app on the machine takes; dig would read only /etc/resolv.conf. The resolver waits about a minute for a nameserver that gives no reply, such as a split DNS route to a machine that is off.
    private func resolverAnswer() -> String? {
        let lookup = exec("dscacheutil", ["-q", "host", "-a", "name", probeName], seconds: 3)
        return lookup.out.firstMatch(of: /^ip_address:\s*(\S+)$/.anchorsMatchLineEndings()).map { String($0.1) }
    }

    private func answerCheck(_ dnsmasq: Dnsmasq, _ answer: String?, manual: Bool, firewallBlocks: Bool) -> Check {
        let ip = dnsmasq.ip
        let label = "dnsmasq on the Tailscale IP (\(ip)) answers .internal with it"
        if answer == ip {
            return .green(.dnsmasqAnswer, label)
        }
        let heard = answer
            .map { "answers \($0)" } ?? (firewallBlocks ? "no answer: the macOS firewall blocks it" : "no answer")
        // No reply: devsite's dnsmasq is missing or stopped. An old IP in devsite's config: dnsmasq rereads its listen address only on a restart. Any other reply comes from a server that is not devsite's, which the setup leaves alone.
        if answer != nil, dnsmasq.staleIp == nil {
            return .red(
                .dnsmasqAnswer, label,
                "\(heard), from a DNS server that is not devsite's",
                fix: """
                if it is your own dnsmasq, make it answer `address=/internal/\(ip)`, \
                or stop it listening on \(ip)
                """,
            )
        }
        if manual {
            return .red(
                .dnsmasqAnswer, label, heard,
                fix: """
                make a DNS server on \(ip):53 answer .internal with \(ip); \(manualNote("dnsmasq.run")), \
                so init runs no dnsmasq
                """,
            )
        }
        guard dnsmasq.binary != nil else {
            return .red(
                .dnsmasqAnswer, label,
                "\(heard), and devsite finds dnsmasq through Homebrew, which is not on this machine",
                fix: "install Homebrew, then \(initFix)",
            )
        }
        let stale = dnsmasq.staleIp.map { ": devsite's config names \($0), the Tailscale IP before it changed" } ?? ""
        return .red(.dnsmasqAnswer, label, heard + stale, fix: initFix, hasStep: true)
    }

    /// nil when the firewall is off or Homebrew's dnsmasq is not installed.
    private func firewallCheck(_ dnsmasq: Dnsmasq) -> Check? {
        guard let binary = dnsmasq.binary, exists(binary), firewall.isOn else { return nil }
        let label = "the macOS firewall lets other machines reach devsite's dnsmasq"
        return firewallListCheck(.dnsmasqFirewall, label, resolvedPath(binary))
    }

    /// A devsite update can change the watcher or the LaunchDaemon, and the installed copies change only when the setup's dnsmasq step runs, as a red check here makes an update start it. nil when neither is written yet; the answer check covers that.
    private func filesCheck(_ dnsmasq: Dnsmasq) -> Check? {
        let written = [dnsmasq.paths.watcher, dnsmasq.paths.plist].filter(exists)
        guard !written.isEmpty else { return nil }
        let label = "devsite's dnsmasq watcher and LaunchDaemon are up to date"
        let old = dnsmasqChanges(dnsmasq).map(\.abs).filter(written.contains)
        guard !old.isEmpty else { return .green(.dnsmasqFiles, label) }
        let detail = "\(old.joined(separator: " and ")) \(old.count == 1 ? "is" : "are") from another devsite version"
        return .red(.dnsmasqFiles, label, detail, fix: initFix, hasStep: true)
    }

    /// devsite's dnsmasq runs with devsite's config; pgrep reads root's processes with no root.
    private func dnsmasqRunning(_ dnsmasq: Dnsmasq) -> Bool {
        exec("pgrep", ["-f", "--conf-file=\(dnsmasq.paths.conf)"], seconds: TimeLimit.read).status == 0
    }

    /// With Tailscale on, the machine asks through the split DNS route, which reaches the main machine's dnsmasq, and it answers with its own IP: this machine's IP when this machine is the main machine. With no reply from the dnsmasq above, this machine's lookup could only time out.
    private func resolverCheck(_ dnsmasq: Dnsmasq, _ answer: String?, _ peers: [PeerState]) -> Check {
        let split = readSplitDns(dnsmasq.ip)
        let main = if case let .elsewhere(ips, _) = split, ips.count == 1 {
            ips[0]
        } else {
            dnsmasq.ip
        }
        let label = "this machine resolves .internal to \(main)"
        guard answer != nil else { return .skipped(.dnsmasqResolver, label, "nothing answers on \(dnsmasq.ip) yet") }
        let resolved = resolverAnswer()
        if resolved == main {
            return .green(.dnsmasqResolver, label)
        }
        return .red(
            .dnsmasqResolver, label,
            resolved.map { "resolves to \($0)" } ?? "no answer",
            fix: resolverFix(dnsmasqAnswers: answer == dnsmasq.ip, routed: routeAnswers(split, peers)),
        )
    }

    private func resolverFix(dnsmasqAnswers: Bool, routed: Bool) -> String {
        if !dnsmasqAnswers {
            return "see the dnsmasq check above"
        }
        if !routed {
            return "the Tailscale split DNS route decides where this machine asks: see the Tailscale checks"
        }
        if tailscaleDnsOff() {
            return """
            Use Tailscale DNS is off, so this machine sends no lookup through the split DNS route: \
            run `tailscale set --accept-dns=true`
            """
        }
        return """
        the split DNS route and dnsmasq both work, so this machine answers .internal another way: \
        delete an /etc/resolver/internal file, or run `sudo killall -HUP mDNSResponder` \
        to drop an earlier failed lookup
        """
    }

    /// peers: the other machines' nodes, as this machine's node reaches them.
    func probeDnsmasq(_ settings: Settings, _ peers: [PeerState]) -> DnsmasqProbe {
        let tailscale = tailscaleIp()
        switch tailscale {
        case .absent:
            return DnsmasqProbe(tailscale: tailscale, dnsmasq: nil, checks: [])
        case let .noIp(why, _):
            let skipped = Check.skipped(.dnsmasqAnswer, "dnsmasq on the Tailscale IP answers .internal with it", why)
            return DnsmasqProbe(tailscale: tailscale, dnsmasq: nil, checks: [skipped])
        case let .ip(ip):
            let dnsmasq = findDnsmasq(ip)
            let heard = digAnswer(ip)
            let firewall = settings.dnsmasqRunManual ? nil : firewallCheck(dnsmasq)
            let blocks = if case .red = firewall?.state { dnsmasqRunning(dnsmasq) } else { false }
            let answer = answerCheck(dnsmasq, heard, manual: settings.dnsmasqRunManual, firewallBlocks: blocks)
            let files = settings.dnsmasqRunManual ? nil : filesCheck(dnsmasq)
            let checks = [answer, firewall, files, resolverCheck(dnsmasq, heard, peers)].compactMap(\.self)
            return DnsmasqProbe(tailscale: tailscale, dnsmasq: dnsmasq, checks: checks)
        }
    }
}

func describeDnsmasq(_ probe: DnsmasqProbe) -> String {
    guard let dnsmasq = probe.dnsmasq else {
        if case let .noIp(why, _) = probe.tailscale {
            return "none, \(why)"
        }
        return "none, Tailscale is not on this machine"
    }
    guard dnsmasq.confNow != nil else {
        return "devsite's config \(dnsmasq.paths.conf) is not written; the Tailscale IP is \(dnsmasq.ip)"
    }
    return "devsite's config \(dnsmasq.paths.conf), listens on \(dnsmasq.staleIp ?? dnsmasq.ip)"
}
