// `devsite uninstall`'s questions about things the user or other machines also use: the split DNS route, the trust of Caddy's local CA, and Caddy's and dnsmasq's Homebrew installs.
import DevsiteNode
import Foundation

private let dnsAdminUrl = "https://login.tailscale.com/admin/dns"

private enum RouteSecret {
    case storedByApp
    case readBySecurity(String)
}

extension Context {
    func planShared(_ temps: TempFiles) async -> SharedPlan {
        var plan = SharedPlan()
        await planRoute(&plan)
        let settings = try? readSettings(self).get()
        let install: KnownInstall? = settings.flatMap {
            if case let .known(install) = findCaddy($0) {
                install
            } else {
                nil
            }
        }
        if let install {
            await planTrust(install, temps, &plan)
        }
        planBrew(install, caddyManual: settings?.caddyRunManual ?? false, &plan)
        return plan
    }

    /// The secret the route calls need: nil when the Keychain holds none uninstall can read; an empty secret reads the one devsite.app stored, which this binary alone reads; one stored before #180 trusts `security`, which reads it with no prompt.
    private func routeSecret() -> RouteSecret? {
        switch secretState() {
        case .missing:
            return nil
        case .devsiteApp:
            return .storedByApp
        case .anyProgram:
            let read = exec("security", ["find-generic-password"] + secretArgs + ["-w"])
            return read.status == 0 && !read.out.isEmpty ? .readBySecurity(read.out) : nil
        }
    }

    private func planRoute(_ plan: inout SharedPlan) async {
        guard let held = routeSecret() else { return }
        let secret = if case let .readBySecurity(text) = held {
            text
        } else {
            nil as String?
        }
        plan.showOauthClientLink = true
        if case .answered = await readNode(),
           let other = await readPeers().first(where: { $0.state == .sameProtocol })
        {
            plan.notes.append("\(other.machine)'s node answers, so it takes over the split DNS route.")
            return
        }
        guard let route = await readRoute(secret: secret, env: env) else {
            plan.notes.append("""
            devsite could not read the split DNS route from Tailscale's API, so it leaves the route. On your last \
            machine, delete the internal nameserver in the Tailscale admin console: \(dnsAdminUrl)
            """)
            return
        }
        guard !route.isEmpty else { return }
        let env = env
        plan.route = SharedItem(
            heading: "The split DNS route",
            details: [
                "It sends your phone's .internal lookups to \(route.joined(separator: ", ")).",
                "No other machine's node answers, so no machine takes it over.",
            ],
            question: "Delete the internal split DNS route from your tailnet?",
            defaultYes: true,
            done: "The internal split DNS route is deleted.",
            kept: "The internal split DNS route stays.",
            run: {
                guard await deleteRoute(secret: secret, env: env) else {
                    throw StepFailure("""
                    Tailscale's API did not delete the route. Delete the internal nameserver in the Tailscale \
                    admin console: \(dnsAdminUrl)
                    """)
                }
            },
        )
    }

    /// sudo prints no command, so the run prints it first.
    private func rootChange(_ command: [String]) -> () async throws -> Void {
        { [self] in
            write("  sudo \(shellLine(command))\n")
            guard runAsRoot([[command]]) else { throw StepFailure("`sudo \(shellLine(command))` failed") }
        }
    }

    func inTerminal(_ command: [String]) -> () async throws -> Void {
        { [self] in
            guard runInTerminal(command[0], Array(command.dropFirst())) == 0 else {
                throw StepFailure("`\(shellLine(command))` failed")
            }
        }
    }

    private func planTrust(_ install: KnownInstall, _ temps: TempFiles, _ plan: inout SharedPlan) async {
        guard let root = await caRootFile(findStorage(install), fallback: temps.write("")),
              exec("security", ["verify-cert", "-c", root, "-p", "ssl"]).status == 0 else { return }
        plan.items.append(SharedItem(
            heading: "Caddy's local CA",
            details: [
                "This machine trusts it in the System keychain.",
                "Its files in Caddy's storage stay, so a later init reuses the root your other devices trust.",
            ],
            question: "Stop trusting Caddy's local CA on this machine?",
            defaultYes: false,
            done: "This machine no longer trusts Caddy's local CA.",
            kept: "This machine still trusts Caddy's local CA.",
            run: rootChange(["caddy", "untrust", "--cert", root]),
        ))
    }

    private func caddyServiceLoaded() -> Bool {
        let brew = exec("brew", ["services", "info", "caddy", "--json"])
        guard brew.status == 0,
              let list = try? JSONSerialization.jsonObject(with: Data(brew.out.utf8)) as? [[String: Any]]
        else {
            return false
        }
        return list.first?["loaded"] as? Bool == true
    }

    /// devsite does not record whether it installed these, so each one stays unless the user answers y. caddy.run manual hands every action on the Caddy process to the user, so uninstall asks nothing about its service.
    private func planBrew(_ install: KnownInstall?, caddyManual: Bool, _ plan: inout SharedPlan) {
        guard let prefix = brewPrefix() else { return }
        let caddyInstalled = exists("\(prefix)/opt/caddy")
        if caddyInstalled, !caddyManual, caddyServiceLoaded() {
            let stop = ["brew", "services", "stop", "caddy"]
            plan.items.append(SharedItem(
                heading: "Caddy's Homebrew service",
                details: ["It starts Caddy at login. Your own Caddy sites may need it."],
                question: "Stop Caddy's Homebrew service (brew services stop caddy)?",
                defaultYes: false,
                done: "Caddy's Homebrew service is stopped.",
                kept: "Caddy's Homebrew service stays.",
                run: install?.user == .root ? rootChange(stop) : inTerminal(stop),
            ))
        }
        for (formula, name) in [("caddy", "Caddy"), ("dnsmasq", "dnsmasq")] where exists("\(prefix)/opt/\(formula)") {
            plan.items.append(SharedItem(
                heading: "\(name) from Homebrew",
                details: ["devsite does not record whether it installed it. Other tools of yours may use it."],
                question: "Uninstall \(name) (brew uninstall \(formula))?",
                defaultYes: false,
                done: "\(name) is uninstalled.",
                kept: "\(name) stays.",
                run: inTerminal(["brew", "uninstall", formula]),
            ))
        }
    }

    /// False when the user said yes and the change failed.
    func askItem(_ item: SharedItem, _ terminal: Int32) async -> Bool {
        write("\n\(paint(.bold, item.heading))\n")
        for detail in item.details {
            write("  \(paint(.dim, detail))\n")
        }
        guard confirm(paint(.bold, item.question), defaultYes: item.defaultYes, terminal: terminal) else {
            write("\(item.kept)\n")
            return true
        }
        do {
            try await item.run()
            write("\(paint(.green, item.done))\n")
            return true
        } catch {
            writeFailure(error)
            return false
        }
    }

    /// True when every change the user said yes to ran.
    func askShared(_ plan: SharedPlan, _ terminal: Int32) async -> Bool {
        var succeeded = true
        for note in plan.notes {
            write("\n\(paint(.dim, note))\n")
        }
        for item in plan.items {
            succeeded = await askItem(item, terminal) && succeeded
        }
        if plan.showOauthClientLink {
            write("\n\(paint(.dim, """
            Tailscale does not let devsite's secret delete the Tailscale OAuth client. Once no machine runs devsite, \
            delete the client on the Trust credentials page: \(trustCredentialsUrl)
            """))\n")
        }
        return succeeded
    }
}
