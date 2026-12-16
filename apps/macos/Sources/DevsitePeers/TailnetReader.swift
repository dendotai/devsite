// The node's part of the tailnet (#66): this machine's Tailscale IPs and user, the other machines, and the user and the IPs of a device that calls.
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers

/// A machine that is asleep or off drops the packets, so a call waits this long for no answer. During a page's burst on the other machine, over a tailnet path through a Tailscale relay server, the slowest answer took 1.56 s, and a lost SYN adds 1 s (#271).
let peerSeconds = 2.5
private let tailscaleSeconds = 3.0

package struct Peer: Sendable, Equatable {
    package let machine: String
    package let ip: String

    package init(machine: String, ip: String) {
        self.machine = machine
        self.ip = ip
    }
}

/// name: this machine's Tailscale device name. machines: every other machine of this user; peers: those Tailscale lists as online.
package struct Tailnet: Sendable {
    package let ips: [String]
    package let name: String
    package let user: Int
    package let machines: [Peer]
    package let peers: [Peer]

    /// The one Tailscale IP that other nodes call and key this machine by.
    package var selfIp: String? {
        peerIp(of: ips)
    }
}

private func ips(of device: [String: Any]) -> [String] {
    (device["TailscaleIPs"] as? [Any])?.compactMap { $0 as? String } ?? []
}

/// How long the node keeps a `tailscale whois` answer for an IP: during a page's burst one run took 1.24 s, and the other node waits 2.5 s for its whole answer (#269). A Tailscale IP stays with its device.
private let whoisSeconds = 60.0

/// What this machine's Tailscale tells the node, and the last reading of it.
package final class TailnetReader: Sendable {
    private let env: [String: String]
    private let lastRead = NIOLockedValueBox<Tailnet?>(nil)
    private let whoisKept = NIOLockedValueBox<[String: (who: (user: Int, ips: [String]), until: Date)]>([:])
    private let localApiKept = NIOLockedValueBox<LocalApi?>(nil)

    package init(env: [String: String]) {
        self.env = env
    }

    /// The tailnet as the last `refresh` read it; nil before the first one, and while Tailscale is not running.
    package var last: Tailnet? {
        lastRead.withLockedValue { $0 }
    }

    /// Reads the tailnet and keeps it as `last`.
    @discardableResult
    package func refresh() async -> Tailnet? {
        let net = await read()
        lastRead.withLockedValue { $0 = net }
        return net
    }

    private func tailscale(_ args: [String]) async -> String? {
        await tailscaleCall(args, env: env, seconds: tailscaleSeconds).run().succeeded
    }

    /// This machine's Tailscale IPs and user, and the other machines of the same user: a phone runs no node. A request asks only the machines Tailscale lists as online, which spares a wait on a machine that sleeps; the takeover vote asks every machine. nil when Tailscale is not running.
    package func read() async -> Tailnet? {
        guard let out = await tailscale(["status", "--json"]),
              let status = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
              status["BackendState"] as? String == "Running",
              let own = status["Self"] as? [String: Any],
              let user = jsonInt(own["UserID"])
        else { return nil }
        func peer(of device: [String: Any]) -> Peer? {
            guard device["OS"] as? String == "macOS", jsonInt(device["UserID"]) == user,
                  let ip = peerIp(of: ips(of: device)), let machine = device["HostName"] as? String
            else { return nil }
            return Peer(machine: machine, ip: ip)
        }
        let devices = (status["Peer"] as? [String: Any] ?? [:]).values.compactMap { $0 as? [String: Any] }
        return Tailnet(
            ips: ips(of: own),
            name: own["HostName"] as? String ?? "",
            user: user,
            machines: devices.compactMap(peer),
            peers: devices.filter { $0["Online"] as? Bool != false }.compactMap(peer),
        )
    }

    /// The Tailscale user who owns a tailnet IP, and every IP of that device; nil for an address outside the tailnet.
    package func whois(_ ip: String) async -> (user: Int, ips: [String])? {
        if let kept = whoisKept.withLockedValue({ $0[ip] }), kept.until > Date() {
            return kept.who
        }
        guard let who = await runWhois(ip) else { return nil }
        whoisKept.withLockedValue { $0[ip] = (who, Date().addingTimeInterval(whoisSeconds)) }
        return who
    }

    private func runWhois(_ ip: String) async -> (user: Int, ips: [String])? {
        let asked = await localApiWhois(ip)
        guard let out = asked != nil ? asked : await tailscale(["whois", "--json", ip]),
              let answer = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
              let user = jsonInt((answer["UserProfile"] as? [String: Any])?["ID"])
        else { return nil }
        let addresses = ((answer["Node"] as? [String: Any])?["Addresses"] as? [Any]) ?? []
        let deviceIps = addresses.compactMap { ($0 as? String)?.replacing(/\/\d+$/, with: "") }
        return (user, deviceIps)
    }

    /// The answer of `tailscale whois --json`, from the LocalAPI the CLI itself calls: 2–4 ms, where a run of the CLI took 60 ms and once 1.24 s during a page's burst (#271). nil when this Tailscale publishes no LocalAPI port or a test stands in for the CLI, which then answers.
    private func localApiWhois(_ ip: String) async -> String? {
        guard env.devsite.tailscale == nil else { return nil }
        for fresh in [false, true] {
            let kept = localApiKept.withLockedValue { $0 }
            guard let api = fresh || kept == nil ? await findLocalApi(env: env) : kept else { return nil }
            localApiKept.withLockedValue { $0 = api }
            guard let url = URL(string: "http://127.0.0.1:\(api.port)/localapi/v0/whois?addr=\(addressOf(ip, 1))")
            else { return nil }
            var request = URLRequest(url: url, timeoutInterval: tailscaleSeconds)
            request.setValue(
                "Basic " + Data(":\(api.token)".utf8).base64EncodedString(),
                forHTTPHeaderField: "authorization",
            )
            request.setValue("localapi", forHTTPHeaderField: "sec-tailscale")
            // A new Tailscale start gives a new port and token: a failed call looks them up once more.
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200
            else { continue }
            return String(bytes: data, encoding: .utf8)
        }
        return nil
    }

    /// Whether the device at a Tailscale IP is up: `tailscale ping` sends a disco ping, which passes through neither device's firewall nor Tailscale's access rules, so a device whose node no call reaches still answers (#126). A machine that sleeps or is off gives no pong.
    package func pongs(_ ip: String) async -> Bool {
        let out = await tailscale(["ping", "--c", "1", "--timeout", "\(Int(peerSeconds * 1000))ms", ip])
        return out?.contains("pong") ?? false
    }
}

/// Tailscale's LocalAPI on this Mac: a localhost port and the token it asks for.
private struct LocalApi: Sendable {
    let port: Int
    let token: String
}

/// The LocalAPI's port and token where Tailscale's CLI finds them (safesocket_darwin.go): the standalone app links /Library/Tailscale/ipnport to the port beside a `sameuserproof-<port>` token file the admin group reads; the App Store app's extension holds open a `sameuserproof-<port>-<token>` file, which `lsof` names.
private func findLocalApi(env: [String: String]) async -> LocalApi? {
    let dir = "/Library/Tailscale"
    if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "\(dir)/ipnport"),
       let port = Int(target),
       let token = try? String(contentsOfFile: "\(dir)/sameuserproof-\(port)", encoding: .utf8)
           .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty
    {
        return LocalApi(port: port, token: token)
    }
    let args = ["-n", "-a", "-u\(getuid())", "-c", "IPNExtension", "-F"]
    let lsof = await ProgramCall("/usr/sbin/lsof", args, env: env, seconds: tailscaleSeconds).run()
    guard let out = lsof.succeeded else { return nil }
    for line in out.split(separator: "\n") where line.hasPrefix("n") {
        let parts = (String(line) as NSString).lastPathComponent.split(separator: "-")
        if parts.count == 3, parts[0] == "sameuserproof", let port = Int(parts[1]) {
            return LocalApi(port: port, token: String(parts[2]))
        }
    }
    return nil
}
