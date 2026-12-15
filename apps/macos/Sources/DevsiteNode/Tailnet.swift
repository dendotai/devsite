// The node's part of the tailnet (#66): this machine's Tailscale IPs and user, the other machines' nodes, and the check on each call a node answers.
import Foundation
import NIOConcurrencyHelpers

/// Each call between nodes carries this number, and each answer carries the answering node's; a node on another number shows in `doctor`.
public let peerProtocol = 1
let protocolHeader = "devsite-protocol"

/// A machine that is asleep or off drops the packets, so a call waits this long for no answer. During a page's burst on the other machine, over a tailnet path through a Tailscale relay server, the slowest answer took 1.56 s, and a lost SYN adds 1 s (#271).
let peerSeconds = 2.5
private let tailscaleSeconds = 3.0
private let tailscaleAppCli = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

struct Peer: Sendable, Equatable {
    let machine: String
    let ip: String
}

/// name: this machine's Tailscale device name. machines: every other machine of this user; peers: those Tailscale lists as online.
struct Tailnet: Sendable {
    let ips: [String]
    let name: String
    let user: Int
    let machines: [Peer]
    let peers: [Peer]

    /// The one Tailscale IP that other nodes call and key this machine by.
    var selfIp: String? {
        peerIp(of: ips)
    }
}

/// A dotted IPv4 address, as Tailscale lists one beside its IPv6 address.
public func isIpv4(_ address: String) -> Bool {
    address.wholeMatch(of: /\d{1,3}(?:\.\d{1,3}){3}/) != nil
}

/// The one Tailscale IP of a machine that other nodes call and key it by.
public func peerIp(of ips: [String]) -> String? {
    ips.first(where: isIpv4) ?? ips.first
}

/// An IPv6 address takes brackets before its port.
func addressOf(_ ip: String, _ port: Int) -> String {
    ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)"
}

/// A node whose peer port another program holds on its Tailscale IP listens on the first free port of these instead, so every node can find it with no lookup service; with these taken too, on a port the OS gives, which it tells the other nodes (#127).
func fallbackPorts(_ port: Int) -> [Int] {
    (1 ... 4).map { port + $0 }
}

/// DEVSITE_TAILSCALE names the CLI for a stand-in in tests. The machine App Store and standalone Tailscale apps put no `tailscale` on PATH; their CLI sits inside the app. That CLI, run with no terminal as launchd runs the node, starts the Tailscale GUI and prints no answer; TAILSCALE_BE_CLI=1 makes it act as the CLI.
func tailscale(_ args: [String], env: [String: String]) async -> String? {
    var cliEnv = env
    cliEnv["TAILSCALE_BE_CLI"] = "1"
    if let standIn = env["DEVSITE_TAILSCALE"], !standIn.isEmpty {
        return await run(standIn, args, env: cliEnv, seconds: tailscaleSeconds)
    }
    let cli = programPath("tailscale", env: withHomebrewPath(env)) ?? tailscaleAppCli
    return await run(cli, args, env: cliEnv, seconds: tailscaleSeconds)
}

private func ips(of device: [String: Any]) -> [String] {
    (device["TailscaleIPs"] as? [Any])?.compactMap { $0 as? String } ?? []
}

/// This machine's Tailscale IPs and user, and the other machines of the same user: a phone runs no node. A request asks only the machines Tailscale lists as online, which spares a wait on a machine that sleeps; the takeover vote asks every machine. nil when Tailscale is not running.
func readTailnet(env: [String: String]) async -> Tailnet? {
    guard let out = await tailscale(["status", "--json"], env: env),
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

/// How long the node keeps a `tailscale whois` answer for an IP: during a page's burst one run took 1.24 s, and the other node waits 1.5 s for its whole answer (#269). A Tailscale IP stays with its device.
private let whoisSeconds = 60.0

private let whoisKept = NIOLockedValueBox<[String: (who: (user: Int, ips: [String]), until: Date)]>([:])

/// The Tailscale user who owns a tailnet IP, and every IP of that device; nil for an address outside the tailnet.
func whois(_ ip: String, env: [String: String]) async -> (user: Int, ips: [String])? {
    if let kept = whoisKept.withLockedValue({ $0[ip] }), kept.until > Date() {
        return kept.who
    }
    guard let who = await runWhois(ip, env: env) else { return nil }
    whoisKept.withLockedValue { $0[ip] = (who, Date().addingTimeInterval(whoisSeconds)) }
    return who
}

private func runWhois(_ ip: String, env: [String: String]) async -> (user: Int, ips: [String])? {
    let asked = await localApiWhois(ip, env: env)
    guard let out = asked != nil ? asked : await tailscale(["whois", "--json", ip], env: env),
          let answer = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
          let user = jsonInt((answer["UserProfile"] as? [String: Any])?["ID"])
    else { return nil }
    let addresses = ((answer["Node"] as? [String: Any])?["Addresses"] as? [Any]) ?? []
    let deviceIps = addresses.compactMap { ($0 as? String)?.replacing(/\/\d+$/, with: "") }
    return (user, deviceIps)
}

/// Tailscale's LocalAPI on this Mac: a localhost port and the token it asks for.
private struct LocalApi: Sendable {
    let port: Int
    let token: String
}

private let localApiKept = NIOLockedValueBox<LocalApi?>(nil)

/// The answer of `tailscale whois --json`, from the LocalAPI the CLI itself calls: 2–4 ms, where a run of the CLI took 60 ms and once 1.24 s during a page's burst (#271). nil when this Tailscale publishes no LocalAPI port or a test stands in for the CLI, which then answers.
private func localApiWhois(_ ip: String, env: [String: String]) async -> String? {
    guard env["DEVSITE_TAILSCALE"]?.isEmpty ?? true else { return nil }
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
    guard let out = await run("/usr/sbin/lsof", args, env: env, seconds: tailscaleSeconds) else { return nil }
    for line in out.split(separator: "\n") where line.hasPrefix("n") {
        let parts = (String(line) as NSString).lastPathComponent.split(separator: "-")
        if parts.count == 3, parts[0] == "sameuserproof", let port = Int(parts[1]) {
            return LocalApi(port: port, token: String(parts[2]))
        }
    }
    return nil
}

/// Whether the device at a Tailscale IP is up: `tailscale ping` sends a disco ping, which passes through neither device's firewall nor Tailscale's access rules, so a device whose node no call reaches still answers (#126). A machine that sleeps or is off gives no pong.
func pongs(_ ip: String, env: [String: String]) async -> Bool {
    let out = await tailscale(["ping", "--c", "1", "--timeout", "\(Int(peerSeconds * 1000))ms", ip], env: env)
    return out?.contains("pong") ?? false
}
