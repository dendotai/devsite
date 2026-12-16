// What the node takes from Tailscale: the tailnet, the owner of an IP, and the connections to and from the other machines. A test gives several nodes one tailnet in memory.
import DevsiteForwarding
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

package typealias ChannelSetUp = @Sendable (any Channel) -> EventLoopFuture<Void>

package protocol Tailscale: Sendable {
    /// This machine's Tailscale IPs and user, and the other machines of the same user; nil when Tailscale is not running.
    func tailnet() async -> Tailnet?
    /// The Tailscale user who owns a tailnet IP, and every IP of that device; nil for an address outside the tailnet.
    func whois(_ ip: String) async -> (user: Int, ips: [String])?
    /// Whether the device at a Tailscale IP is up, also when no call reaches its node.
    func pongs(_ ip: String) async -> Bool
    /// Opens a connection to a port of another machine, or fails after the seconds.
    func connect(
        to ip: String, port: Int, within seconds: Double, on loop: any EventLoop, setUp: @escaping ChannelSetUp,
    ) -> EventLoopFuture<any Channel>
    /// Listens on a Tailscale IP of this machine, at the port, or at one the OS gives for 0.
    func listen(
        on ip: String, port: Int, loops: any EventLoopGroup, setUp: @escaping ChannelSetUp,
    ) async throws -> (channel: any Channel, port: Int)
    /// The Tailscale IP a connection this machine accepted comes from.
    func callerIp(of address: SocketAddress?) -> String
}

private let tailscaleSeconds = 3.0

private func ips(of device: [String: Any]) -> [String] {
    (device["TailscaleIPs"] as? [Any])?.compactMap { $0 as? String } ?? []
}

/// An IPv4 caller's address on a dual-stack socket, without its `::ffff:` prefix.
func peerAddress(_ address: String) -> String {
    address.hasPrefix("::ffff:") ? String(address.dropFirst(7)) : address
}

/// The Tailscale of this Mac.
package final class MacTailscale: Tailscale {
    private let env: [String: String]
    private let localApiKept = NIOLockedValueBox<LocalApi?>(nil)

    package init(env: [String: String]) {
        self.env = env
    }

    private func run(_ args: [String]) async -> String? {
        await tailscaleCall(args, env: env, seconds: tailscaleSeconds).run().succeeded
    }

    /// A phone runs no node. A request asks only the machines Tailscale lists as online, which spares a wait on a machine that sleeps; the takeover vote asks every machine.
    package func tailnet() async -> Tailnet? {
        guard let out = await run(["status", "--json"]),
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

    package func whois(_ ip: String) async -> (user: Int, ips: [String])? {
        let asked = await localApiWhois(ip)
        guard let out = asked != nil ? asked : await run(["whois", "--json", ip]),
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

    /// `tailscale ping` sends a disco ping, which passes through neither device's firewall nor Tailscale's access rules, so a device whose node no call reaches still answers (#126). A machine that sleeps or is off gives no pong.
    package func pongs(_ ip: String) async -> Bool {
        let out = await run(["ping", "--c", "1", "--timeout", "\(Int(peerSeconds * 1000))ms", ip])
        return out?.contains("pong") ?? false
    }

    package func connect(
        to ip: String, port: Int, within seconds: Double, on loop: any EventLoop, setUp: @escaping ChannelSetUp,
    ) -> EventLoopFuture<any Channel> {
        do {
            return try ClientBootstrap(group: loop)
                .connectTimeout(.milliseconds(Int64(seconds * 1000)))
                .channelInitializer(setUp)
                .connect(to: SocketAddress(ipAddress: ip, port: port))
        } catch {
            return loop.makeFailedFuture(error)
        }
    }

    package func listen(
        on ip: String, port: Int, loops: any EventLoopGroup, setUp: @escaping ChannelSetUp,
    ) async throws -> (channel: any Channel, port: Int) {
        let channel = try await ServerBootstrap(group: loops)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer(setUp)
            .bind(to: SocketAddress(ipAddress: ip, port: port)).get()
        return (channel, channel.localAddress?.port ?? port)
    }

    package func callerIp(of address: SocketAddress?) -> String {
        peerAddress(address?.ipAddress ?? "")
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
