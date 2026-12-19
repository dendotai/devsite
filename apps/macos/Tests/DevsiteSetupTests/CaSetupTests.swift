// `devsite setup`'s CA steps and `devsite ca export`: one CA root for every machine, moved through a pipe (#104). `setup --ca -` imports the root and restarts Caddy so it serves it; the trust step trusts the root, and over SSH, where macOS refuses that, names the step left for the machine's screen (#122).
import DevsiteMachine
@testable import DevsiteSetup
import DevsiteSteps
import Foundation
import Testing

private let refused = """
SecTrustSettingsSetTrustSettings: The authorization was denied since no user interaction was possible.
"""

/// How the keychain answers: trusted from the start, made trusted by the trust step, left untrusted by it, or refused for no user interaction.
private enum Keychain {
    case trusted
    case trustedByStep
    case stillUntrusted
    case refusedOverSsh
}

private extension Machine {
    var local: String {
        "\(storage)/pki/authorities/local"
    }

    /// The storage as Caddy leaves it after it served a name: the root with its key, an intermediate, and a certificate it signed.
    func caddyHasServed() {
        write(Pki.shared.rootKey, to: "\(local)/root.key")
        write("old intermediate", to: "\(local)/intermediate.crt")
        write("old intermediate key", to: "\(local)/intermediate.key")
        write("old leaf", to: "\(storage)/certificates/local/web.internal/web.internal.crt")
    }

    /// Caddy serves a chain from the root in its storage, as it does after the restart an import runs; servedOld: it still serves the old root's chain.
    func caddyServesItsRoot(servedOld: Bool = false) {
        write(Pki.shared.otherRoot, to: "\(dir)/other-root.pem")
        write(Pki.shared.served, to: "\(dir)/served.pem")
        write(Pki.shared.otherServed, to: "\(dir)/other-served.pem")
        fake("openssl", """
        [ -n "$DEVSITE_TEST_ADMIN_UP" ] || exit 1
        if \(servedOld ? "false" : "/usr/bin/cmp -s '\(local)/root.crt' '\(dir)/other-root.pem'"); then
          /bin/cat '\(dir)/other-served.pem'
        else
          /bin/cat '\(dir)/served.pem'
        fi
        """)
    }

    func trust(_ keychain: Keychain) {
        let trusted = "\(dir)/trusted"
        if keychain == .trusted {
            write("", to: trusted)
        }
        let add = switch keychain {
        case .trusted, .trustedByStep: "/usr/bin/touch '\(trusted)'"
        case .stillUntrusted: ":"
        case .refusedOverSsh: "echo \(shellQuote(refused)) >&2; exit 1"
        }
        fake("security", """
        case "$1" in
        find-generic-password) echo '    "icmt"<blob>="Only devsite.app reads this secret with no prompt."' ;;
        verify-cert) [ -e '\(trusted)' ] || exit 1 ;;
        add-trusted-cert) \(add) ;;
        esac
        """)
    }
}

/// A Caddy that runs under `brew services` with devsite's route, the CA root `root` in its storage, a node, and a sudo that runs its script.
private func caMachine(root: String? = Pki.shared.root, keychain: Keychain = .trusted) throws -> Machine {
    let machine = Machine(root: root)
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.brewInstalls()
    machine.caddyServesItsRoot()
    machine.fake("caddy", "exit 0")
    machine.trust(keychain)
    machine.sudoRunsScript()
    machine.env["DEVSITE_CADDY_WAIT_MS"] = "500"
    return machine
}

private let otherRootText = Pki.shared.otherRoot + Pki.shared.otherKey
/// The leaf of the chain Caddy serves: a certificate that is no CA.
private let leafPem = String(Pki.shared.served.split(separator: "-----END CERTIFICATE-----")[
    0,
]) + "-----END CERTIFICATE-----\n"

private func importing(keys: String? = "y") -> Input {
    Input(piped: otherRootText, keys: keys.map { [(applyPrompt, $0)] } ?? [])
}

@Test func `--ca - on a machine with no CA root: the root goes into Caddy's storage`() throws {
    let machine = try caMachine(root: nil)
    let result = machine.run(["setup", "--ca", "-"], input: importing())
    #expect(result.stdout.contains("put the imported CA root into Caddy's storage"))
    #expect(readText("\(machine.local)/root.crt") == Pki.shared.otherRoot)
    #expect(readText("\(machine.local)/root.key") == Pki.shared.otherKey)
    #expect(result.status == 0)
}

@Test func `--ca - over a different root: names what it replaces, asks, and n changes nothing`() throws {
    let machine = try caMachine()
    machine.caddyHasServed()
    let before = machine.snapshot()
    let result = machine.run(["setup", "--ca", "-"], input: importing(keys: "n"))
    #expect(result.stdout.contains("replace Caddy's CA root"))
    #expect(result.stdout.contains("replaces Test Root (SHA-256 "))
    #expect(result.stdout.contains(") with Other Root (SHA-256 "))
    #expect(result.stdout.contains(
        "deletes the intermediate and the certificates the old root signed; Caddy signs new ones",
    ))
    #expect(result.stdout.contains("\(applyPrompt) [Y/n] n"))
    #expect(machine.snapshot() == before)
    #expect(result.status == 1)
}

@Test func `--ca - over a different root, y: replaced, what the old root signed deleted, and Caddy restarted`() throws {
    let machine = try caMachine()
    machine.caddyHasServed()
    let result = machine.run(["setup", "--ca", "-"], input: importing())
    #expect(readText("\(machine.local)/root.crt") == Pki.shared.otherRoot)
    #expect(readText("\(machine.local)/root.key") == Pki.shared.otherKey)
    for gone in [
        "\(machine.local)/intermediate.crt",
        "\(machine.local)/intermediate.key",
        "\(machine.storage)/certificates/local",
    ] {
        #expect(!exists(gone))
    }
    #expect(result.calls.contains("brew services restart caddy"))
    #expect(result.stdout.contains("Manual, per-device (one-time — can't be automated from here):"))
    #expect(result.status == 0)
}

@Test func `--ca - with an untrusted imported root: the trust runs after Caddy restarts`() throws {
    let machine = try caMachine(keychain: .trustedByStep)
    machine.caddyHasServed()
    let result = machine.run(["setup", "--ca", "-"], input: importing())
    let restart = try #require(result.calls.firstIndex(of: "brew services restart caddy"))
    let trust = try #require(result.calls.firstIndex { $0.hasPrefix("security add-trusted-cert") })
    #expect(trust > restart)
    #expect(result
        .calls[trust] ==
        "security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain \(machine.local)/root.crt")
    #expect(result.status == 0)
}

@Test func `--ca - with the root the storage already holds: no CA step`() throws {
    let machine = try caMachine()
    write(Pki.shared.rootKey, to: "\(machine.local)/root.key")
    let result = machine.run(["setup", "--ca", "-"], input: Input(piped: Pki.shared.root + Pki.shared.rootKey))
    #expect(!result.stdout.contains("CA root into"))
    #expect(!result.stdout.contains("replace Caddy's CA root"))
    #expect(result.stdout.contains("Nothing to do"))
    #expect(result.status == 0)
}

@Test(arguments: [
    (Pki.shared.otherRoot + Pki.shared.rootKey, "the private key on standard input is not the certificate's key"),
    (
        Pki.shared.otherRoot,
        "standard input needs one CERTIFICATE and one PRIVATE KEY block, as `devsite ca export` prints them",
    ),
    (leafPem + Pki.shared.rootKey,
     "the certificate on standard input is not a CA certificate"),
])
func `--ca - with stdin that holds no usable root: exit 1, nothing changed`(text: String, error: String) throws {
    let machine = try caMachine()
    let before = machine.snapshot()
    let result = machine.run(["setup", "--ca", "-"], input: Input(piped: text))
    #expect(result.stderr.contains("\(error); nothing changed."))
    #expect(machine.snapshot() == before)
    #expect(result.status == 1)
}

@Test func `--ca with a value other than -: exit 1`() throws {
    let machine = try caMachine()
    let result = machine.run(["setup", "--ca", "root.pem"])
    #expect(result.stderr.contains("--ca takes only -, which reads the CA root from standard input"))
    #expect(result.status == 1)
}

@Test func `--ca - with no terminal to ask on: the replace refused, nothing changed`() throws {
    let machine = try caMachine()
    machine.caddyHasServed()
    // A path that is no terminal, so the run never reaches a terminal of the shell that runs the tests.
    machine.env["DEVSITE_TTY"] = "/dev/null"
    let before = machine.snapshot()
    let result = machine.run(["setup", "--ca", "-"], input: importing(keys: nil))
    #expect(result.stderr.contains("no terminal to ask on — cannot ask for confirmation; nothing changed."))
    #expect(result.stderr.contains("Run `init --ca -` in a terminal"))
    #expect(machine.snapshot() == before)
    #expect(result.status == 1)
}

@Test func `--ca - --dry-run: prints the replace and changes nothing`() throws {
    let machine = try caMachine()
    machine.caddyHasServed()
    let before = machine.snapshot()
    let result = machine.run(["setup", "--ca", "-", "--dry-run"], input: importing(keys: nil))
    #expect(result.stdout.contains("replace Caddy's CA root"))
    #expect(machine.snapshot() == before)
    #expect(result.status == 0)
}

@Test func `--ca - with a keyboard on stdin: says to pipe the root in, and waits for nothing`() throws {
    let machine = try caMachine()
    let result = machine.run(["setup", "--ca", "-"], input: Input(keys: [(applyPrompt, "y")]))
    #expect(result.stderr.contains("--ca - reads the CA root from standard input: pipe it in"))
    #expect(result.status == 1)
}

@Test func `--ca - again after a restart that failed: the root is in place, so it only restarts Caddy`() throws {
    let machine = try caMachine(root: Pki.shared.otherRoot)
    write(Pki.shared.otherKey, to: "\(machine.local)/root.key")
    machine.caddyServesItsRoot(servedOld: true)
    let result = machine.run(["setup", "--ca", "-"], input: importing())
    #expect(!result.stdout.contains("replace Caddy's CA root"))
    #expect(result.stdout.contains("restart Caddy, so it serves certificates from the imported root"))
    #expect(result.calls.contains("brew services restart caddy"))
}

@Test func `--ca - into a Caddy that runs as root: refused, nothing changed`() throws {
    let machine = try caMachine()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(machine.caddyfile)", user: "root")
    let before = machine.snapshot()
    let result = machine.run(["setup", "--ca", "-"], input: importing())
    #expect(result.stderr.contains(
        "init --ca imports only into a Caddy that runs as you; this one runs as root; nothing changed.",
    ))
    #expect(machine.snapshot() == before)
    #expect(result.status == 1)
}

@Test func `--ca - with caddy.run manual: imports the root, runs no brew services, and hands the restart to you`(
) throws {
    let machine = try caMachine()
    machine.caddyHasServed()
    machine.settings(["caddy": ["run": "manual"]])
    let result = machine.run(["setup", "--ca", "-"], input: importing())
    #expect(readText("\(machine.local)/root.crt") == Pki.shared.otherRoot)
    #expect(!result.calls.contains { $0.hasPrefix("brew services start") || $0.hasPrefix("brew services restart") })
    #expect(result.stdout.contains("restart Caddy yourself, so it serves certificates from the imported root"))
    #expect(result.stdout.contains("caddy.run is manual in your devsite settings, so init does not restart it"))
    #expect(result.stdout.contains(
        "\n     restart Caddy: a reload keeps serving the certificates Caddy holds in memory\n",
    ))
    #expect(result.status == 0)
}

@Test func `--ca - into a running Caddy that brew services did not start: refused, nothing changed`() throws {
    let machine = try caMachine()
    machine.caddyProcess("\(machine.prefix)/opt/caddy/bin/caddy run --config \(machine.caddyfile)", servicePid: nil)
    let before = machine.snapshot()
    let result = machine.run(["setup", "--ca", "-"], input: importing())
    #expect(result.stderr.contains("which init cannot restart: stop Caddy, run init --ca - again, then start Caddy"))
    #expect(result.stderr.contains(" to restart Caddy yourself; nothing changed."))
    #expect(machine.snapshot() == before)
    #expect(result.status == 1)
}

// MARK: - The trust

@Test func `an untrusted CA: one root step trusts it, and the phone steps show`() throws {
    let machine = try caMachine(keychain: .stillUntrusted)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("Step 1 of 1: trust Caddy's local CA  [sudo]"))
    #expect(result.stdout.contains(
        "  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "
            + "\(machine.local)/root.crt\n",
    ))
    #expect(machine.sudoScripts(result).count == 1)
    #expect(!result.calls.contains { $0.hasPrefix("caddy reload") })
    #expect(result.stdout.contains(
        "fix: read the output of the step \"trust Caddy's local CA\" above: it ran and this is still red",
    ))
    #expect(result.stdout.contains("Manual, per-device (one-time — can't be automated from here):"))
    #expect(result.stdout.contains("      \(machine.local)/root.crt\n"))
    #expect(!result.stdout.contains("From now on, run `bun dev`"))
}

@Test func `a trust macOS refuses for no one at the screen: every other step runs, and the trust waits for the screen`(
) throws {
    let machine = try caMachine(keychain: .refusedOverSsh)
    try machine.nodeAnswers(status: ["answersOnTailnet": false])
    let unblocked = "\(machine.dir)/unblocked"
    machine.fake("/usr/libexec/ApplicationFirewall/socketfilterfw", """
    case "$1" in
    --getglobalstate) echo 'Firewall is enabled. (State = 1)' ;;
    --getappblocked) [ -e '\(unblocked)' ] || echo "Incoming connection to $2 is blocked " ;;
    --unblockapp) /usr/bin/touch '\(unblocked)' ;;
    esac
    """)
    let result = machine.run(["setup"], typing: "y")
    #expect(result.calls.contains { $0.contains("socketfilterfw --unblockapp") })
    #expect(!result.stdout.contains("Manual, per-device"))
    #expect(result.stderr.contains(refused))
    let next = try #require(result.stdout.components(separatedBy: "Next steps").last)
    #expect(next.contains("trust Caddy's local CA"))
    #expect(next.contains("macOS changes certificate trust only for someone at this machine's screen"))
    #expect(next.contains("     Open devsite.app at this machine's screen\n"))
    let after = try #require(result.stdout.components(separatedBy: "Checks after this run").last)
    #expect(after.contains("✗ that CA is trusted in the keychain"))
    #expect(after.contains("fix: do step 1 below") || after.contains("fix: do step 2 below"))
    #expect(result.status == 1)
}

@Test func `a machine with no CA yet: the trust step has Caddy's admin API make it, then trusts it`() throws {
    let machine = try caMachine(root: nil, keychain: .trustedByStep)
    let pem = Pki.shared.root.replacingOccurrences(of: "\n", with: "\\n")
    machine.fake("curl", "printf '%s' '{\"root_certificate\":\"\(pem)\"}'")
    let result = machine.run(["setup"], typing: "y")
    #expect(result.stdout.contains("trust Caddy's local CA  [sudo]"))
    #expect(result.stdout.contains("<the CA root Caddy's admin API gives>"))
    let trust = try #require(result.calls.first { $0.hasPrefix("security add-trusted-cert") })
    let file = try #require(trust.split(separator: " ").last.map(String.init))
    #expect(result.calls.contains { $0.hasPrefix("curl -s \(machine.env["DEVSITE_CADDY_ADMIN"] ?? "")/pki/ca/local") })
    #expect(file.hasPrefix(machine.dir))
}

@Test func `a trusted CA: no trust step and no phone steps`() throws {
    let machine = try caMachine()
    let result = machine.run(["setup"])
    #expect(result.stdout.contains("Nothing to do"))
    #expect(!result.stdout.contains("Manual, per-device"))
}

// MARK: - ca export

@Test func `ca export prints the CA root certificate and key, and writes no file`() throws {
    let machine = try caMachine()
    write(Pki.shared.rootKey, to: "\(machine.local)/root.key")
    let before = machine.snapshot()
    let result = machine.run(["ca", "export"])
    #expect(result.stdout == "\(trimmedEnd(Pki.shared.root))\n\(trimmedEnd(Pki.shared.rootKey))\n")
    #expect(machine.snapshot() == before)
    #expect(result.status == 0)
}

@Test func `ca export with no CA root in Caddy's storage: exit 1, nothing on stdout`() throws {
    let machine = try caMachine(root: nil)
    let result = machine.run(["ca", "export"])
    #expect(result.stdout.isEmpty)
    #expect(result.stderr.contains("Caddy's storage holds no CA root: \(machine.local)/root.key"))
    #expect(result.status == 1)
}

private func trimmedEnd(_ text: String) -> String {
    String(text.reversed().drop(while: \.isWhitespace).reversed())
}
