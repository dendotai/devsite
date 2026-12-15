// Every DEVSITE_* environment variable devsite.app reads, each in one place; SwiftLint refuses the name of one anywhere else in Sources (`devsite_variable` in .swiftlint.yml). The root watchers' zsh scripts read their own two. All but DEVSITE_PROGRAM are for tests: they point devsite at scratch directories and stand-ins, so no run reads this machine's real setup, and shorten its waits.

/// An empty value, and one of the wrong kind, counts as not set.
package struct DevsiteVariables {
    let env: [String: String]

    private func text(_ name: String) -> String? {
        env[name].flatMap { $0.isEmpty ? nil : $0 }
    }

    private func number(_ name: String) -> Int? {
        text(name).flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil }
    }

    /// A variable in milliseconds.
    private func seconds(_ name: String) -> Double? {
        number(name).map { Double($0) / 1000 }
    }

    private func port(_ name: String) -> Int? {
        text(name).flatMap(portNumber)
    }

    /// `<host>:<port>`, an IPv6 host in brackets.
    private func address(_ name: String) -> (host: String, port: Int)? {
        guard let value = text(name), let colon = value.lastIndex(of: ":"),
              let port = portNumber(String(value[value.index(after: colon)...])) else { return nil }
        let host = value[..<colon]
        return (host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : String(host), port)
    }

    // MARK: - Paths

    /// devsite.app's launcher sets it: the devsite program of the copy that was double-clicked.
    package var program: String? {
        text("DEVSITE_PROGRAM")
    }

    /// devsite's files in the home.
    var userHome: String? {
        text("DEVSITE_USER_HOME")
    }

    /// The paths outside the home.
    var systemRoot: String? {
        text("DEVSITE_SYSTEM_ROOT")
    }

    /// In place of `brew --prefix`.
    var brewPrefix: String? {
        text("DEVSITE_BREW_PREFIX")
    }

    package var tty: String? {
        text("DEVSITE_TTY")
    }

    // MARK: - Stand-ins

    /// The user id; 0 reads as root.
    package var userId: Int? {
        number("DEVSITE_UID")
    }

    /// The Tailscale CLI.
    package var tailscale: String? {
        text("DEVSITE_TAILSCALE")
    }

    /// Tailscale's API.
    var tailscaleApi: String? {
        text("DEVSITE_TAILSCALE_API")
    }

    /// `security`, in place of the Keychain.
    var security: String? {
        text("DEVSITE_SECURITY")
    }

    package var caddyAdmin: String? {
        text("DEVSITE_CADDY_ADMIN")
    }

    /// The devsite node the setup asks.
    package var node: String? {
        text("DEVSITE_NODE")
    }

    /// Its lines `sleep` and `wake` stand for macOS's notifications.
    package var sleepListener: String? {
        text("DEVSITE_SLEEP_LISTENER")
    }

    /// The file a test build's updater writes to.
    package var updaterLog: String? {
        text("DEVSITE_UPDATER_LOG")
    }

    /// The dnsmasq of this machine, as the node asks it.
    package var dnsmasqAt: (host: String, port: Int)? {
        address("DEVSITE_DNSMASQ_AT")
    }

    /// The Caddy of this machine, as the node asks it.
    package var caddyAt: (host: String, port: Int)? {
        address("DEVSITE_CADDY_AT")
    }

    /// This node as other machines reach it.
    package var selfAt: (host: String, port: Int)? {
        address("DEVSITE_SELF_AT")
    }

    /// The port two test nodes on one machine share for each other.
    package var peerPort: Int? {
        port("DEVSITE_PEER_PORT")
    }

    /// The port of another machine's Caddy.
    package var peerCaddyPort: Int? {
        port("DEVSITE_PEER_CADDY_PORT")
    }

    // MARK: - Waits, in seconds

    /// For Caddy's admin API after a start.
    package var caddyWait: Double? {
        seconds("DEVSITE_CADDY_WAIT_MS")
    }

    /// For dnsmasq after a start.
    package var dnsmasqWait: Double? {
        seconds("DEVSITE_DNSMASQ_WAIT_MS")
    }

    /// For the node after a start or a stop.
    package var nodeWait: Double? {
        seconds("DEVSITE_NODE_WAIT_MS")
    }

    /// For a new split DNS route to reach this machine.
    package var routeWait: Double? {
        seconds("DEVSITE_ROUTE_WAIT_MS")
    }

    /// For the Caddy firewall watcher.
    package var firewallWait: Double? {
        seconds("DEVSITE_FIREWALL_WAIT_MS")
    }

    /// The quiet time after a change in Homebrew's `opt`.
    package var brewSettle: Double? {
        seconds("DEVSITE_BREW_SETTLE_MS")
    }

    package var heartbeat: Double? {
        seconds("DEVSITE_HEARTBEAT_MS")
    }

    package var tailnetRefresh: Double? {
        seconds("DEVSITE_TAILNET_REFRESH_MS")
    }

    package var devServerIdle: Double? {
        seconds("DEVSITE_DEV_SERVER_IDLE_MS")
    }

    package var relaySilence: Double? {
        seconds("DEVSITE_RELAY_SILENCE_MS")
    }
}

private func portNumber(_ text: String) -> Int? {
    Int(text).flatMap { (1 ... 65535).contains($0) ? $0 : nil }
}

package extension [String: String] {
    /// This environment's DEVSITE_* variables.
    var devsite: DevsiteVariables {
        DevsiteVariables(env: self)
    }
}
