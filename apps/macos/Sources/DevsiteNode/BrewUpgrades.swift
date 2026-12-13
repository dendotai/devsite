// Keeps Homebrew's Caddy and devsite's dnsmasq reachable from other machines through a `brew upgrade` (#250, ADR 0009). An upgrade leaves the old process running, and the macOS firewall drops other machines' connections to a program it does not list as allowed, or whose file is gone. The node watches `<brew prefix>/opt` with kqueue, because Homebrew deletes and recreates `opt/<formula>` on every upgrade (`Keg#optlink`), and it looks again at its own start. Changes to the firewall's list need root, so the node posts a notify(3) notification to devsite's root LaunchDaemons, which do them.
import Foundation
import NIOConcurrencyHelpers

/// devsite's Caddy firewall watcher lets the installed Caddy through the firewall on this notification.
public let caddyFirewallNotification = "ai.den.devsite.caddy-firewall"
/// devsite's dnsmasq watcher restarts dnsmasq on this notification; its start lets the installed program through the firewall.
public let dnsmasqNotification = "ai.den.devsite.dnsmasq"

/// launchd gives the node no shell PATH, and Homebrew's programs sit in its own bin directory.
private let homebrewBinDirs = ["/opt/homebrew/bin", "/usr/local/bin"]

/// A process `ps` lists, with its start, which `ps` gives to the second.
struct ListedProcess {
    let pid: Int
    let user: String
    let started: Date
    let args: String

    var program: String {
        String(args.split(separator: " ").first ?? "")
    }
}

/// The lines of `ps -axo pid=,user=,lstart=,args=`: lstart is five words, as `Mon Jan  6 10:00:00 2020`, in local time.
func parseProcesses(_ text: String) -> [ListedProcess] {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
    return text.split(separator: "\n").compactMap { line in
        let words = line.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count > 7, let pid = Int(words[0]),
              let started = formatter.date(from: words[2 ... 6].joined(separator: " ")) else { return nil }
        return ListedProcess(
            pid: pid,
            user: String(words[1]),
            started: started,
            args: words[7...].joined(separator: " "),
        )
    }
}

/// What the node reads and runs for the repair. DEVSITE_BREW_PREFIX and DEVSITE_SYSTEM_ROOT point it at a scratch prefix and scratch system programs in tests, as for the setup; DEVSITE_FIREWALL_WAIT_MS shortens the wait for the Caddy firewall watcher.
struct BrewUpgrades {
    let env: [String: String]
    let prefix: String

    private var programEnv: [String: String] {
        let given = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        return env.merging(["PATH": (given + homebrewBinDirs.filter { !given.contains($0) }).joined(separator: ":")]) {
            $1
        }
    }

    private func systemPath(_ path: String) -> String {
        let root = env["DEVSITE_SYSTEM_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? "/"
        return (root as NSString).appendingPathComponent(path)
    }

    private var socketfilterfw: String {
        systemPath("usr/libexec/ApplicationFirewall/socketfilterfw")
    }

    private var dnsmasqConf: String {
        systemPath("Library/Application Support/devsite/dnsmasq.conf")
    }

    private func runs(_ program: String, _ args: [String], seconds: Double = 10) -> String? {
        runNow(program, args, env: programEnv, seconds: seconds)
    }

    /// The installed program of a formula and when Homebrew installed it; a process that started before then runs a program the upgrade or a reinstall replaced. Its status-change time, because a pour keeps the bottle's creation and modification times, from the day the bottle was built.
    private func installed(_ formula: String, _ program: String) -> (path: String, at: Date)? {
        guard let keg = realpath("\(prefix)/opt/\(formula)") else { return nil }
        let path = "\(keg)/\(program)"
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        let changed = info.st_ctimespec
        return (path, Date(timeIntervalSince1970: Double(changed.tv_sec) + Double(changed.tv_nsec) / 1e9))
    }

    private func post(_ notification: String) {
        _ = runs(systemPath("usr/bin/notifyutil"), ["-p", notification])
    }

    private var firewallOn: Bool {
        runs(socketfilterfw, ["--getglobalstate"])?.contains("enabled") == true
    }

    /// The firewall lists the program and lets it take incoming connections, as `devsite doctor` reads `--listapps`.
    private func firewallAllows(_ program: String) -> Bool {
        let lines = (runs(socketfilterfw, ["--listapps"]) ?? "").components(separatedBy: "\n")
        return lines.indices.contains { index in
            lines[index].wholeMatch(of: /\d+ : (.+?)\s*/).map { String($0.1) } == program
                && lines.indices.contains(index + 1) && lines[index + 1].contains("Allow incoming")
        }
    }

    /// caddy.run manual hands every action on the Caddy process to the user (ADR 0004). A settings file devsite cannot read counts as manual: the setup stops on it, and the node acts on nothing it cannot read.
    private var caddyRunManual: Bool {
        guard let data = FileManager.default.contents(atPath: "\(supportDir(env))/config.json") else { return false }
        guard let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return true }
        return (settings["caddy"] as? [String: Any])?["run"] != nil
    }

    /// The pid `brew services` runs Caddy as for this user.
    private var caddyServicePid: Int? {
        guard let text = runs("brew", ["services", "info", "caddy", "--json"], seconds: 30),
              let list = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]]
        else { return nil }
        return (list.first?["pid"] as? NSNumber)?.intValue
    }

    /// Runs the repair once: after an upgrade, at the node's start, or after any other change in `opt`.
    func check() {
        let processes = parseProcesses(runs("ps", ["-axo", "pid=,user=,lstart=,args="]) ?? "")
        checkCaddy(processes)
        checkDnsmasq(processes)
    }

    /// Only Homebrew's Caddy that `brew services` runs as this user gets the restart; a root one, or one of another installer, is the user's to restart (`devsite doctor` names it).
    private func checkCaddy(_ processes: [ListedProcess]) {
        guard !caddyRunManual, let installed = installed("caddy", "bin/caddy") else { return }
        let program = installed.path
        if firewallOn, !firewallAllows(program) {
            logError("the macOS firewall does not let \(program) through; devsite's Caddy firewall watcher adds it")
            post(caddyFirewallNotification)
            if !waitUntilAllowed(program) {
                logError("the macOS firewall still does not let \(program) through; run `devsite doctor`")
            }
        }
        let homebrews = ["\(prefix)/opt/caddy/bin/caddy", "\(prefix)/bin/caddy"]
        guard let caddy = processes.first(where: { process in
            let words = process.args.split(separator: " ")
            return words.count > 1 && words[1] == "run"
                && (homebrews.contains(process.program) || process.program.hasPrefix("\(prefix)/Cellar/caddy/"))
        }), caddy.started < installed.at, caddy.user == NSUserName(), caddyServicePid == caddy.pid else { return }
        logError("Caddy (pid \(caddy.pid)) started before Homebrew installed \(program); restarting it")
        if runs("brew", ["services", "restart", "caddy"], seconds: 60) == nil {
            logError("`brew services restart caddy` failed; run `devsite doctor`")
        }
    }

    private func waitUntilAllowed(_ program: String) -> Bool {
        let wait = env["DEVSITE_FIREWALL_WAIT_MS"].flatMap(Double.init).map { $0 / 1000 } ?? 10
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if firewallAllows(program) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return firewallAllows(program)
    }

    /// devsite's dnsmasq runs as root, so its restart is the dnsmasq watcher's.
    private func checkDnsmasq(_ processes: [ListedProcess]) {
        guard let installed = installed("dnsmasq", "sbin/dnsmasq"),
              let dnsmasq = processes.first(where: {
                  $0.program == "\(prefix)/opt/dnsmasq/sbin/dnsmasq" && $0.args.contains("--conf-file=\(dnsmasqConf)")
              }),
              dnsmasq.started < installed.at else { return }
        logError(
            "devsite's dnsmasq (pid \(dnsmasq.pid)) started before Homebrew installed \(installed.path); restarting it",
        )
        post(dnsmasqNotification)
    }
}

private func realpath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// The watch lives as long as the process.
private nonisolated(unsafe) let kept = NIOLockedValueBox<[Any]>([])

/// Starts the watch of `<brew prefix>/opt` and runs the repair once. Nothing with no Homebrew or no `opt` yet: Homebrew makes `opt` with its first formula, and the node's next start watches it. DEVSITE_BREW_SETTLE_MS: the quiet time after the last change before the repair runs, shortened in tests.
func watchBrewUpgrades(env: [String: String]) {
    let queue = DispatchQueue(label: "devsite.brew-upgrades")
    queue.async {
        let given = env["DEVSITE_BREW_PREFIX"].flatMap { $0.isEmpty ? nil : $0 }
        guard let prefix = given ?? BrewUpgrades(env: env, prefix: "").brewPrefix() else { return }
        let upgrades = BrewUpgrades(env: env, prefix: prefix)
        let descriptor = open("\(prefix)/opt", O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: .write,
            queue: queue,
        )
        let settle = env["DEVSITE_BREW_SETTLE_MS"].flatMap(Int.init) ?? 3000
        var pending: DispatchWorkItem?
        source.setEventHandler {
            pending?.cancel()
            let work = DispatchWorkItem { upgrades.check() }
            pending = work
            queue.asyncAfter(deadline: .now() + .milliseconds(settle), execute: work)
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        kept.withLockedValue { $0.append(source) }
        upgrades.check()
    }
}

extension BrewUpgrades {
    func brewPrefix() -> String? {
        runs("brew", ["--prefix"])?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
