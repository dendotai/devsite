// The relay (#109): a request for a name live on another machine goes over HTTPS to that machine's Caddy, never to its dev server, which stays on 127.0.0.1 behind the LAN guard (ADR 0002). Every machine serves from one CA root (#104), so this machine's root checks the other machine's certificate. Network.framework makes the TLS connection (ADR 0006).
import Foundation
import Network
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOTransportServices
import Security

/// The receiving node serves a request with this header from its own projects only, so two nodes never pass one request back and forth.
public let relayedHeader = "devsite-relayed"

private let adminSeconds = 2.0
/// The limit holds for the whole call, not for each packet.
private let adminSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = adminSeconds
    return URLSession(configuration: config)
}()

/// A machine that sleeps or left the tailnet drops the packets, so a relay whose TLS handshake does not end in this time gives up. The answer has no limit: a dev server can take long to build a page.
private let connectMilliseconds: Int64 = 1500

/// noRoot: the node cannot read this machine's CA root. root: another CA root signed the certificate. tls: the handshake failed for another reason (a name the certificate does not hold, an alert from that Caddy). unreachable: no answer. gone: that machine closed its heartbeat connection while the request waited.
enum RelayFailure: Error {
    case noRoot
    case root
    case tls(String)
    case unreachable
    case gone
}

private func hostname(of host: String) -> String {
    host.replacing(/:\d+$/, with: "")
}

/// The DER bytes of a PEM certificate.
private func der(ofPem pem: String) -> Data? {
    let body = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
    return Data(base64Encoded: body)
}

/// Why the check of a certificate failed, for the page the browser gets.
private func failure(ofTrust error: CFError?) -> RelayFailure {
    let code = error.map { CFErrorGetCode($0) } ?? 0
    switch OSStatus(code) {
    case errSecHostNameMismatch:
        return .tls("ERR_TLS_CERT_ALTNAME_INVALID")
    case errSecCertificateExpired, errSecCertificateNotValidYet:
        return .tls("CERT_HAS_EXPIRED")
    default:
        return .root
    }
}

final class Relay: Sendable {
    private let env: [String: String]
    private let group = NIOTSEventLoopGroup(loopCount: 1)
    /// Read once and kept until another root signs a certificate, as `init --ca -` can replace this machine's root.
    private let root = NIOLockedValueBox<Data?>(nil)
    /// A page loads many modules, so the TLS connections to each Caddy stay open between requests, by IP and name.
    private let idle = NIOLockedValueBox<[String: [Channel]]>([:])
    /// The exchanges sent to each machine that have no answer yet, by its IP.
    private let waiting = NIOLockedValueBox<[String: [ObjectIdentifier: Exchange]]>([:])

    init(env: [String: String]) {
        self.env = env
    }

    /// Every machine's Caddy listens on 443; DEVSITE_PEER_CADDY_PORT gives the test's stand-in Caddy its port.
    var caddyPort: Int {
        env["DEVSITE_PEER_CADDY_PORT"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } ?? 443
    }

    private func readRoot() async -> Data? {
        if let kept = root.withLockedValue({ $0 }) {
            return kept
        }
        // DEVSITE_CADDY_ADMIN points at a mock of the admin API in tests.
        let admin = env["DEVSITE_CADDY_ADMIN"] ?? "http://localhost:2019"
        guard let url = URL(string: "\(admin)/pki/ca/local") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: adminSeconds)
        // Caddy's admin API answers 403 to a request with an empty origin.
        request.setValue(admin, forHTTPHeaderField: "origin")
        guard let (data, response) = try? await adminSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pem = body["root_certificate"] as? String, let bytes = der(ofPem: pem)
        else { return nil }
        root.withLockedValue { $0 = bytes }
        return bytes
    }

    /// A TLS connection to the peer's Caddy for the name the browser asked, checked against this machine's root alone. The failure, when it comes, names why.
    func open(
        to peer: Peer, host: String, http: Bool,
    ) async -> Result<Channel, RelayFailure> {
        let key = idleKey(peer, host)
        if http, let kept = takeIdle(key) {
            return .success(kept)
        }
        guard let rootDer = await readRoot(), let certificate = SecCertificateCreateWithData(nil, rootDer as CFData)
        else { return .failure(.noRoot) }
        let verdict = NIOLockedValueBox<RelayFailure?>(nil)
        let tls = tlsOptions(name: hostname(of: host), root: certificate, verdict: verdict)
        let address: SocketAddress
        do {
            address = try SocketAddress(ipAddress: peer.ip, port: caddyPort)
        } catch {
            return .failure(.unreachable)
        }
        let connecting = NIOTSConnectionBootstrap(group: group)
            .connectTimeout(.milliseconds(connectMilliseconds))
            // A failed handshake ends the connect at once, where Network.framework would wait for a better network.
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            .tlsOptions(tls)
            .channelInitializer { channel in
                http ? channel.pipeline.addHTTPClientHandlers() : channel.eventLoop.makeSucceededVoidFuture()
            }
            .connect(to: address)
        do {
            let channel = try await connecting.get()
            channel.closeFuture.whenComplete { _ in
                self.idle.withLockedValue { $0[key]?.removeAll { $0 === channel } }
            }
            return .success(channel)
        } catch {
            if let found = verdict.withLockedValue({ $0 }) {
                if case .root = found {
                    root.withLockedValue { $0 = nil }
                }
                return .failure(found)
            }
            if case let NWError.tls(status) = error {
                return .failure(.tls("TLS error \(status)"))
            }
            return .failure(.unreachable)
        }
    }

    /// TLS for the name the browser asked, trusting this machine's root alone; a failed check leaves its reason in verdict.
    private func tlsOptions(
        name: String, root: SecCertificate, verdict: NIOLockedValueBox<RelayFailure?>,
    ) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, name)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trustRef, complete in
            let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, name as CFString))
            SecTrustSetAnchorCertificates(trust, [root] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            var error: CFError?
            let trusted = SecTrustEvaluateWithError(trust, &error)
            if !trusted {
                verdict.withLockedValue { $0 = failure(ofTrust: error) }
            }
            complete(trusted)
        }, DispatchQueue.global())
        return tls
    }

    private func idleKey(_ peer: Peer, _ host: String) -> String {
        "\(peer.ip) \(hostname(of: host))"
    }

    private func takeIdle(_ key: String) -> Channel? {
        idle.withLockedValue { idle in
            while let channel = idle[key]?.popLast() {
                if channel.isActive {
                    return channel
                }
            }
            return nil
        }
    }

    /// A connection whose answer ended, for the next request to the same machine and name; it leaves the list when that Caddy closes it.
    func keep(_ channel: Channel, peer: Peer, host: String) {
        idle.withLockedValue { $0[idleKey(peer, host), default: []].append(channel) }
    }

    func track(_ exchange: Exchange, ip: String) {
        waiting.withLockedValue { $0[ip, default: [:]][ObjectIdentifier(exchange)] = exchange }
    }

    func settled(_ exchange: Exchange, ip: String) {
        waiting.withLockedValue { $0[ip]?[ObjectIdentifier(exchange)] = nil }
    }

    /// A machine whose devsite node closed its heartbeat connection, as it does before the machine sleeps: a request that waits on it would wait with no limit.
    func gone(_ ips: [String]) {
        let cut = waiting
            .withLockedValue { waiting in ips.flatMap { waiting.removeValue(forKey: $0)?.values ?? [:].values } }
        for exchange in cut {
            exchange.onNodeLoop { exchange.abort(RelayFailure.gone) }
        }
    }

    func explain(_ failure: RelayFailure, host: String, peer: Peer) -> String {
        let name = hostname(of: host)
        let address = addressOf(peer.ip, caddyPort)
        switch failure {
        case .noRoot:
            return "devsite: \(name) runs on \(peer.machine), and this machine's devsite node cannot read the CA root "
                + "from Caddy's admin API (GET /pki/ca/local), so it cannot check \(peer.machine)'s certificate.\n"
        case .root:
            return "devsite: \(name) runs on \(peer.machine), whose Caddy serves a certificate "
                + "this machine's CA root does not sign. Run `devsite ca export` on this machine, "
                + "and pipe its output into `devsite init --ca -` on \(peer.machine).\n"
        case let .tls(code):
            return "devsite: \(name) runs on \(peer.machine), and the TLS handshake with its Caddy at \(address) "
                + "failed (\(code)).\n"
        case .gone:
            return "devsite: \(name) runs on \(peer.machine), which went to sleep or stopped its devsite node.\n"
        case .unreachable:
            return "devsite: \(name) runs on \(peer.machine), and its Caddy does not answer at \(address).\n"
        }
    }
}
