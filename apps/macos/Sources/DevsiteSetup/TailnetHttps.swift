// `doctor`'s HTTPS request to a running project's `.internal` name over this machine's Tailscale IP (#250). The macOS firewall lets loopback through, so the checks that call 127.0.0.1 stay green while it drops every connection from another machine; this request takes the path the other machines take.
import Foundation

private let requestSeconds = 5

extension Context {
    /// None with no Tailscale; skipped while Tailscale is down or no project runs, since Caddy signs a certificate only for a name the node knows. Any HTTP status counts: the check asks whether Caddy answers, and the certificate checks judge the certificate.
    func tailnetHttpsChecks(_ node: NodeAnswer, _ tailscale: TailscaleIp) -> [Check] {
        let anyLabel = "other machines reach a project's .internal name"
        let running = if case let .answered(status) = node {
            status.projects.filter { $0.value.live == true }.keys.sorted().first
        } else {
            String?.none
        }
        let label = running.map { "other machines reach \($0).internal on this machine's Tailscale IP" } ?? anyLabel
        switch tailscale {
        case .absent:
            return []
        case let .noIp(why, _):
            return [.skipped(label, why)]
        case let .ip(ip):
            guard let running else { return [.skipped(label, "no project runs on this machine")] }
            return [tailnetHttpsCheck(label, host: "\(running).internal", ip: ip)]
        }
    }

    private func tailnetHttpsCheck(_ label: String, host: String, ip: String) -> Check {
        let url = "https://\(host)/"
        let resolve = "\(host):443:\(ip)"
        // -k: the request asks only whether Caddy answers; the certificate checks above judge the chain and its trust.
        let result = exec("curl", [
            "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "\(requestSeconds)", "--noproxy", "*", "-k",
            "--resolve", resolve, url,
        ], seconds: Double(requestSeconds + 2))
        if result.status == 0, let code = Int(result.out), code > 0 {
            return .green(label, "HTTP \(code) from https://\(host) on \(ip)")
        }
        let why = switch result.status {
        case 7: "nothing accepts connections on \(ip):443"
        case 28: "no answer from \(ip):443 within \(requestSeconds) s"
        case 35: "the connection to \(ip):443 closed during the TLS handshake"
        default: "no HTTP answer from \(ip):443 (curl exit \(result.status))"
        }
        return .red(
            label, why,
            fix: "\(initFix); if this stays red, `curl -vk --resolve \(resolve) \(url)` shows where the request stops",
        )
    }
}
