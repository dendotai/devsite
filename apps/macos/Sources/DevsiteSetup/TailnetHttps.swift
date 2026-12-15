// `doctor`'s HTTPS request to a running project's `.internal` name over this machine's Tailscale IP (#250). The macOS firewall lets loopback through, so the checks that call 127.0.0.1 stay green while it drops every connection from another machine; this request takes the path the other machines take.
import DevsiteSteps

private let requestSeconds = 5.0

extension CheckId {
    static let tailnetHttps = CheckId("tailnet-https")
}

extension Context {
    /// None with no Tailscale. Skipped while Tailscale is down, the node or Caddy's admin API does not answer (their own checks are red), or no project runs, since Caddy signs a certificate only for a name the node knows.
    func tailnetHttpsChecks(_ node: NodeAnswer, _ tailscale: TailscaleIp, caddyUp: Bool, for printer: ChecksPrinter)
        -> [Check]
    {
        guard case let .answered(status) = node else {
            let skipped = Check.skipped(.tailnetHttps, anyProjectLabel, "the devsite node does not answer")
            return tailscale.isAbsent ? [] : [skipped]
        }
        let running = status.projects.filter(\.value.live).keys.sorted().first
        let label = running.map { "other machines reach \($0).internal on this machine's Tailscale IP" }
            ?? anyProjectLabel
        switch tailscale {
        case .absent:
            return []
        case let .noIp(why, _):
            return [.skipped(.tailnetHttps, label, why)]
        case let .ip(ip):
            guard let running else { return [.skipped(.tailnetHttps, label, "no project runs on this machine")] }
            guard caddyUp else { return [.skipped(.tailnetHttps, label, "Caddy's admin API does not answer")] }
            return [tailnetHttpsCheck(label, host: "\(running).internal", ip: ip, for: printer)]
        }
    }

    private func tailnetHttpsCheck(_ label: String, host: String, ip: String, for printer: ChecksPrinter) -> Check {
        let url = "https://\(host)/"
        let resolve = "\(host):443:\(ip)"
        let seconds = formatSeconds(requestSeconds)
        // -k: the request asks only whether Caddy answers; the certificate checks above judge the chain and its trust.
        let result = exec("curl", [
            "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", seconds, "--noproxy", "*", "-k",
            "--resolve", resolve, url,
        ], seconds: requestSeconds + 2)
        // A status counts even when curl fails after it (a body cut off at the time limit): Caddy answered.
        if let code = Int(result.out), code > 0 {
            return .green(.tailnetHttps, label, "HTTP \(code) from https://\(host) on \(ip)")
        }
        let why = switch result.status {
        case 7: "nothing accepts connections on \(ip):443"
        case 28: "no answer from \(ip):443 within \(seconds) s"
        case 35: "the connection to \(ip):443 closed during the TLS handshake"
        default: "no HTTP answer from \(ip):443 (curl exit \(result.status))"
        }
        let shows = "`curl -vk --resolve \(resolve) \(url)` shows where the request stops"
        return .red(
            .tailnetHttps, label, why,
            fix: printer == .setup ? shows : "\(initFix); if this stays red, \(shows)",
        )
    }
}

private let anyProjectLabel = "other machines reach a project's .internal name"

private extension TailscaleIp {
    var isAbsent: Bool {
        if case .absent = self { true } else { false }
    }
}
