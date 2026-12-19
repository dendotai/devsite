// devsite's own dnsmasq (ADR 0003): one root dnsmasq under devsite's LaunchDaemon, listening on this machine's Tailscale IP only and answering `.internal` with that IP, so the phone resolves dev URLs through Tailscale split DNS. This file holds its config, its checks, the setup's steps, its removal, and its restart after a `brew upgrade`. A dnsmasq the user runs is never changed, and no /etc/resolver file is written.
import DevsiteMachine
import DevsiteSteps
import Foundation

let dnsmasqLabel = "ai.den.devsite.dnsmasq"

let dnsmasqDaemon = RootDaemon(
    label: dnsmasqLabel, title: "devsite's dnsmasq", job: "devsite's dnsmasq",
    scriptName: "dnsmasq-watcher.zsh", script: renderDnsmasqWatcher(),
)

/// binary: Homebrew's dnsmasq, nil with no Homebrew on this machine. confNow: devsite's config as it is on disk. staleIp: the listen address of that config, when it names another IP.
package struct Dnsmasq {
    package let ip: String
    let binary: String?
    let confNow: String?
    let staleIp: String?
}

/// Where this machine's own `.internal` lookups go, as Tailscale's split DNS route says. mainIp: the IP they must get; answers: the machine the route names answers; dnsOff: whether this machine sends no lookup through the route, read only when the lookup fails.
package struct InternalLookups {
    let mainIp: String
    let answers: Bool
    let dnsOff: () -> Bool

    package init(mainIp: String, answers: Bool, dnsOff: @escaping () -> Bool) {
        self.mainIp = mainIp
        self.answers = answers
        self.dnsOff = dnsOff
    }
}

func renderDnsmasqConf(_ ip: String) -> String {
    """
    # devsite's dnsmasq (ADR 0003): answers .internal with this machine's Tailscale IP, on that IP only.
    # `devsite init` rewrites this file when the Tailscale IP changes.
    listen-address=\(ip)
    bind-interfaces
    no-resolv
    no-hosts
    no-poll
    pid-file=
    address=/internal/\(ip)

    """
}

package extension CheckId {
    static let dnsmasqAnswer = CheckId("dnsmasq-answer")
    static let dnsmasqFirewall = CheckId("dnsmasq-firewall")
    static let dnsmasqFiles = CheckId("dnsmasq-files")
    static let dnsmasqResolver = CheckId("dnsmasq-resolver")
}

package extension Set<CheckId> {
    /// What the step that writes and starts devsite's dnsmasq changes.
    static let dnsmasqRun: Set = [.dnsmasqAnswer, .dnsmasqFirewall, .dnsmasqFiles]
}

extension Context {
    package var dnsmasqPaths: RootDaemonPaths {
        dnsmasqDaemon.paths(env)
    }

    private func findDnsmasq(_ ip: String) -> Dnsmasq {
        let confNow = readText(dnsmasqConf(env))
        let listen = confNow?.firstMatch(of: /^listen-address=(.+)$/.anchorsMatchLineEndings())?.1
            .trimmingCharacters(in: .whitespaces)
        return Dnsmasq(
            ip: ip,
            binary: brewPrefix(env).map { "\($0)/opt/dnsmasq/sbin/dnsmasq" },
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

    /// nil when neither file is written yet; the answer check covers that.
    private func filesCheck(_ dnsmasq: Dnsmasq) -> Check? {
        let paths = dnsmasqPaths
        let written = [paths.watcher, paths.plist].filter(exists)
        guard !written.isEmpty else { return nil }
        return dnsmasqDaemon.filesCheck(.dnsmasqFiles, old: changes(dnsmasq).map(\.abs).filter(written.contains))
    }

    /// devsite's dnsmasq runs with devsite's config; pgrep reads root's processes with no root.
    private func dnsmasqRunning() -> Bool {
        exec("pgrep", ["-f", "--conf-file=\(dnsmasqConf(env))"], seconds: TimeLimit.read).status == 0
    }

    /// With Tailscale on, the machine asks through the split DNS route, which reaches the main machine's dnsmasq, and it answers with its own IP: this machine's IP when this machine is the main machine. With no reply from the dnsmasq above, this machine's lookup could only time out.
    private func resolverCheck(_ dnsmasq: Dnsmasq, _ answer: String?, _ lookups: InternalLookups) -> Check {
        let label = "this machine resolves .internal to \(lookups.mainIp)"
        guard answer != nil else { return .skipped(.dnsmasqResolver, label, "nothing answers on \(dnsmasq.ip) yet") }
        let resolved = resolverAnswer()
        if resolved == lookups.mainIp {
            return .green(.dnsmasqResolver, label)
        }
        return .red(
            .dnsmasqResolver, label,
            resolved.map { "resolves to \($0)" } ?? "no answer",
            fix: resolverFix(dnsmasqAnswers: answer == dnsmasq.ip, lookups),
        )
    }

    private func resolverFix(dnsmasqAnswers: Bool, _ lookups: InternalLookups) -> String {
        if !dnsmasqAnswers {
            return "see the dnsmasq check above"
        }
        if !lookups.answers {
            return "the Tailscale split DNS route decides where this machine asks: see the Tailscale checks"
        }
        if lookups.dnsOff() {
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

    /// ip: this machine's Tailscale IP. runManual: the dnsmasq.run setting hands the DNS server to the user.
    package func readDnsmasq(ip: String, runManual: Bool, _ lookups: InternalLookups) -> (Dnsmasq, checks: [Check]) {
        let dnsmasq = findDnsmasq(ip)
        let heard = digAnswer(ip)
        let firewall = runManual ? nil : firewallCheck(dnsmasq)
        let blocks = if case .red = firewall?.state { dnsmasqRunning() } else { false }
        let answer = answerCheck(dnsmasq, heard, manual: runManual, firewallBlocks: blocks)
        let files = runManual ? nil : filesCheck(dnsmasq)
        return (dnsmasq, [answer, firewall, files, resolverCheck(dnsmasq, heard, lookups)].compactMap(\.self))
    }

    /// The line `doctor` prints above the checks.
    package func describe(_ dnsmasq: Dnsmasq) -> String {
        let conf = dnsmasqConf(env)
        guard dnsmasq.confNow != nil else {
            return "devsite's config \(conf) is not written; the Tailscale IP is \(dnsmasq.ip)"
        }
        return "devsite's config \(conf), listens on \(dnsmasq.staleIp ?? dnsmasq.ip)"
    }
}

// MARK: - The steps and the removal

package extension Context {
    /// devsite's files that differ from what the setup writes.
    private func changes(_ dnsmasq: Dnsmasq) -> [FileChange] {
        let conf = dnsmasqConf(env)
        let confChange = rootFileChange(conf, "devsite's dnsmasq config", renderDnsmasqConf(dnsmasq.ip))
        return [confChange].compactMap(\.self)
            + dnsmasqDaemon.changes(env, args: [dnsmasq.binary ?? "dnsmasq", conf, firewall.program])
    }

    /// The install of Homebrew's dnsmasq when it is missing, then one root step: write devsite's files when they differ, and load or restart dnsmasq.
    func planDnsmasq(_ dnsmasq: Dnsmasq, _ temps: TempFiles) -> DaemonPlan {
        let changes = changes(dnsmasq)
        let runs = """
        devsite's LaunchDaemon \(dnsmasqPaths.plist) runs dnsmasq as root with \(dnsmasqConf(env)) while this \
        machine has a Tailscale IP: it listens on \(dnsmasq.ip) only and answers .internal with \(dnsmasq.ip)
        """
        var details = [runs, "before each start, it lets dnsmasq through the macOS firewall"]
        if let stale = dnsmasq.staleIp {
            details.append(
                "the Tailscale IP changed from \(stale); dnsmasq rereads it only on a restart, so sudo runs again",
            )
        }
        var steps: [Step] = []
        if let formula = dnsmasq.binary, !exists(formula) {
            steps.append(Step(text: "install dnsmasq with Homebrew", fixes: [], action: .run {
                guard runInTerminal("brew", ["install", "dnsmasq"]) == 0 else {
                    throw StepFailure("`brew install dnsmasq` failed")
                }
            }))
        }
        steps.append(Step(
            text: "\(changes.isEmpty ? "restart" : "run") devsite's dnsmasq on \(dnsmasq.ip)", details: details,
            fixes: .dnsmasqRun, action: .root(dnsmasqDaemon.runCommands(self, changes, temps)),
        ))
        return DaemonPlan(steps: steps, changes: changes)
    }

    /// launchd returns before dnsmasq binds, and the checks after the run ask it.
    func waitForDnsmasq(_ ip: String) async {
        let wait = env.devsite.dnsmasqWait ?? 3
        let deadline = Date().addingTimeInterval(wait)
        while digAnswer(ip) != ip, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    /// A dnsmasq of the user's own is never touched (ADR 0003).
    func removeDnsmasq() -> RootRemoval? {
        dnsmasqDaemon.removal(self, otherFiles: [dnsmasqConf(env)])
    }

    /// Homebrew's dnsmasq, which other tools of the user's may use.
    func dnsmasqItems() -> [SharedItem] {
        [formulaItem("dnsmasq", name: "dnsmasq")].compactMap(\.self)
    }
}

// MARK: - After a Homebrew upgrade

/// Asks the watcher to restart a dnsmasq that started before Homebrew installed its program; its start lets the new program through the firewall (ADR 0009). It runs as root, so its restart is the watcher's.
package func restartUpgradedDnsmasq(_ env: [String: String], prefix: String, _ processes: [ListedProcess]) {
    guard let installed = installedProgram(prefix: prefix, "dnsmasq", "sbin/dnsmasq"),
          let dnsmasq = processes.first(where: {
              $0.program == "\(prefix)/opt/dnsmasq/sbin/dnsmasq"
                  && $0.args.contains("--conf-file=\(dnsmasqConf(env))")
          }),
          dnsmasq.started < installed.at else { return }
    logError(
        "devsite's dnsmasq (pid \(dnsmasq.pid)) started before Homebrew installed \(installed.path); restarting it",
    )
    dnsmasqDaemon.notify(env)
}
