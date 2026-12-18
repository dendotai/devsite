// The real Caddy on devsite's route and Caddyfile as the setup writes them (#297), on scratch ports of 127.0.0.1, so its route, its pass to the main machine, and its "node not running" page are checked as a browser meets them.
@testable import DevsiteCaddy
import DevsiteMachine
import DevsiteNodeApi
import Foundation
import Network
import NIOConcurrencyHelpers
import NIOCore
import NIOTransportServices
import Testing

/// The page a test's Caddy answers in place of the "node not running" page, so a test compares the whole body. Its braces and its blank line check that the route's heredoc keeps the page as it is.
let downPage = "<title>devsite</title>\n<style> a { color: red; } </style>\n\n<p>node not running</p>"

/// What a test's Caddy is set up with. node, main, dns: what devsite's route reaches, which is this machine's node, the main machine's Caddy (port 443 on a real machine), and Tailscale's DNS as `host:port`.
struct CaddySetUp {
    var node: Int
    var main: Int
    var dns: String
    /// The port that stands for 443 on this machine; nil for one no other test takes.
    var port: Int?
    /// Caddy's storage, which holds its CA; nil for a fresh one.
    var storage: String?
    /// The CA root file the pass to the main machine checks the main machine's certificate against; nil checks none, as the private CA is in no trust store of the test's.
    var trust: String?
}

/// A scratch directory, deleted with the object.
final class ScratchDir: Sendable {
    let path = FileManager.default.temporaryDirectory.appending(path: "devsite-caddy-\(UUID().uuidString)").path

    init() throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// Writes devsite.d into dir as the setup writes it.
func writeDevsiteFiles(into dir: String, page: String) throws {
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for file in try devsiteFiles(page: page) {
        try file.text.write(toFile: "\(dir)/\(file.name)", atomically: true, encoding: .utf8)
    }
}

/// `caddy` from PATH or Homebrew, as the setup runs it.
func caddyProgram() throws -> String {
    try #require(
        programPath("caddy", env: ProcessInfo.processInfo.environment),
        "no caddy on PATH: brew install caddy, or the version in apps/macos/Tests/CADDY_VERSION",
    )
}

/// One `caddy run`, stopped with the test.
final class RealCaddy: Sendable {
    let port: Int
    private let process: Process
    /// Signalled once Caddy exits. `waitUntilExit` hears of the exit only on the run loop of the thread that started the process, which a test task never runs again.
    private let exited = DispatchSemaphore(value: 0)
    private let log = NIOLockedValueBox("")
    private let dir: ScratchDir

    fileprivate init(_ setUp: CaddySetUp) async throws {
        port = try setUp.port ?? ClosedPort().port
        dir = try ScratchDir()
        try writeDevsiteFiles(into: "\(dir.path)/devsite.d", page: downPage)
        let route = "\(dir.path)/devsite.d/\(nodeRouteFile)"
        try String(contentsOfFile: route, encoding: .utf8).replacing(port: port, setUp)
            .write(toFile: route, atomically: true, encoding: .utf8)
        // A Caddyfile of the user's own, with a global block, as the setup edits it. Caddy's storage cleanup at start can delete a certificate's directory while Caddy saves into it, and the retry comes 60 s later; a fresh storage has nothing to clean.
        let own = "{\n\tadmin off\n\tauto_https disable_redirects\n\tskip_install_trust\n\thttps_port \(port)\n"
            + "\tstorage_clean_interval off\n}\n"
        let caddyfile = "\(dir.path)/Caddyfile"
        try planCaddyfile(own, pinRoot: setUp.storage ?? "\(dir.path)/storage", dropBinds: false).next
            .write(toFile: caddyfile, atomically: true, encoding: .utf8)

        process = Process()
        process.executableURL = try URL(fileURLWithPath: caddyProgram())
        process.arguments = ["run", "--config", caddyfile]
        process.standardOutput = FileHandle.nullDevice
        let stderr = Pipe()
        process.standardError = stderr
        stderr.fileHandleForReading.readabilityHandler = { [log] handle in
            let data = handle.availableData
            // At the end of the stream the handler is called again at once, with no data, for as long as it is set.
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            log.withLockedValue { $0 += String(bytes: data, encoding: .utf8) ?? "" }
        }
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
        let started = await eventually(within: 20) {
            guard self.process.isRunning else { return true }
            return await self.takesTls()
        }
        try #require(started && process.isRunning, "Caddy did not start: \(log.withLockedValue { $0 })")
    }

    /// A TLS handshake for web.internal completes.
    private func takesTls() async -> Bool {
        guard let channel = try? await NIOTSConnectionBootstrap(group: NIOTSEventLoopGroup.singleton)
            .connectTimeout(.seconds(1)).tlsOptions(trustingAnyCertificate(of: "web.internal"))
            .connect(host: "127.0.0.1", port: port).get()
        else { return false }
        try? await channel.close()
        return true
    }

    /// Kills Caddy, as a test needs no graceful shutdown, and returns once its process is gone.
    func stop() {
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        // A deadline, so a Caddy that never exits fails its test and keeps the thread pool free.
        if exited.wait(timeout: .now() + 10) == .timedOut {
            Issue.record("Caddy (pid \(process.processIdentifier)) did not exit within 10 s of SIGKILL")
            return
        }
        // Signalled again, so a second stop returns too.
        exited.signal()
    }
}

private extension String {
    /// devsite's route on the test's ports. A route that changed must not reach this machine's real Caddy, node, or DNS, so each text must be there.
    func replacing(port: Int, _ setUp: CaddySetUp) throws -> String {
        let check = setUp.trust.map { "tls_trust_pool file \($0)" } ?? "tls_insecure_skip_verify"
        let edits = [
            ("*.internal, *.localhost {", "*.internal:\(port), *.localhost:\(port) {"),
            // The test's Caddy signs one certificate for each name at its start, so it asks no node.
            ("\t\ton_demand\n", ""),
            // Whole tokens, before the node's port goes in.
            ("127.0.0.1:443 {", "127.0.0.1:\(port) {"),
            ("port 443\n", "port \(setUp.main)\n"),
            ("127.0.0.1:\(nodePort)", "127.0.0.1:\(setUp.node)"),
            ("100.100.100.100", setUp.dns),
            ("dial_timeout", "\(check)\n\t\t\tdial_timeout"),
        ]
        var text = self
        for (from, into) in edits {
            try #require(text.contains(from), "devsite's route holds no \(from)")
            text = text.replacingOccurrences(of: from, with: into)
        }
        return text
    }
}

/// TLS for the name over HTTP/1.1 that takes any certificate, as a test's Caddy signs from a CA no trust store holds.
func trustingAnyCertificate(of name: String) -> NWProtocolTLS.Options {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_tls_server_name(options, name)
    sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
    sec_protocol_options_set_verify_block(options, { _, _, complete in complete(true) }, .global())
    return tls
}

/// The Caddys and DNS servers of one test, stopped after it.
final class Caddys: Sendable {
    private let started = NIOLockedValueBox<[RealCaddy]>([])
    private let dnsServers = NIOLockedValueBox<[DnsStandIn]>([])

    static func run(_ test: (Caddys) async throws -> Void) async throws {
        let caddys = Caddys()
        defer { caddys.stopAll() }
        try await test(caddys)
    }

    private init() {}

    func start(_ setUp: CaddySetUp) async throws -> RealCaddy {
        let caddy = try await RealCaddy(setUp)
        started.withLockedValue { $0.append(caddy) }
        return caddy
    }

    /// A DNS server in place of Tailscale's, as `host:port`.
    func dns() async throws -> String {
        try await dns(replies: true)
    }

    /// A DNS server in place of Tailscale's that never replies.
    func silentDns() async throws -> String {
        try await dns(replies: false)
    }

    private func dns(replies: Bool) async throws -> String {
        let server = try await DnsStandIn(replies: replies)
        dnsServers.withLockedValue { $0.append(server) }
        return server.address
    }

    private func stopAll() {
        for caddy in started.withLockedValue({ $0 }) {
            caddy.stop()
        }
        for server in dnsServers.withLockedValue({ $0 }) {
            server.stop()
        }
    }
}
