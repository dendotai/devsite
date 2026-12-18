// The Tailscale OAuth client secret (`dns` scope) that lets the devsite node write the split DNS route (#110, #180): its check, the setup's steps, its read for `uninstall`, and its removal. devsite.app stores it in the login Keychain, so only devsite.app reads it with no prompt; the user keeps a copy in their secret store.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps
import Foundation

/// Tailscale prints an OAuth client secret as `tskey-client-<client ID>-<secret>`.
func isOauthSecret(_ text: String) -> Bool {
    text.wholeMatch(of: /tskey-client-[A-Za-z0-9]+-[A-Za-z0-9]+/) != nil
}

let trustCredentialsUrl = "https://console.tailscale.com/admin/settings/trust-credentials"
let secretItem = "login Keychain, service \(secretService), account \(secretAccount)"

private let secretLabel = """
the login Keychain holds the Tailscale OAuth client secret, so the devsite node can write the split DNS route
"""
private let secretStep = """
store the Tailscale OAuth client secret in the login Keychain, so the devsite node writes the split DNS route
"""
private let storeFailed = """
devsite.app could not store the secret, so it stays in the login Keychain the old way, which any program reads
"""
/// The exit status of devsite.app's `store-secret` for a locked login Keychain.
package let keychainLockedStatus: Int32 = 3

extension CheckId {
    static let tailscaleSecret = CheckId("tailscale-secret")
}

/// missing: the Keychain holds no secret. anyProgram: it holds one stored before #180, which any program reads with no prompt. devsiteApp: it holds one only devsite.app reads with no prompt. unreadable: devsite.app stored it, yet the running node reads none: the Keychain lets only the build that stored it read it with no prompt, or it was locked when the node read it.
enum SecretState {
    case missing
    case anyProgram
    case devsiteApp
    case unreadable
}

enum RouteSecret {
    case storedByApp
    case readBySecurity(String)
}

extension Context {
    /// `security` with no -w prints the item's attributes and never the password, so this check keeps the secret out of the output and shows no prompt.
    func secretState() -> SecretState {
        let found = exec(
            "security", ["find-generic-password"] + secretArgs, seconds: TimeLimit.read,
        )
        guard found.status == 0 else { return .missing }
        return found.out.contains("\"icmt\"<blob>=\"\(secretComment)\"") ? .devsiteApp : .anyProgram
    }

    /// As secretState, with the node's answer: a secret devsite.app stored that the node does not read is unreadable.
    func secretState(readBy node: NodeAnswer) -> SecretState {
        let state = secretState()
        guard case .devsiteApp = state, case let .answered(status) = node,
              status.route == .noSecret else { return state }
        return .unreadable
    }

    func secretCheck(_ state: SecretState) -> Check {
        switch state {
        case .devsiteApp:
            .green(.tailscaleSecret, secretLabel)
        case .unreadable:
            .red(
                .tailscaleSecret, secretLabel,
                """
                the devsite node cannot read it: another build of devsite.app stored it, \
                or the login Keychain was locked
                """,
                fix: "run `bunx devsite init`. It asks for the secret again.",
                hasStep: true,
            )
        case .anyProgram:
            .red(
                .tailscaleSecret, secretLabel,
                "stored the old way: the node cannot read it, and any program can",
                fix: """
                run `bunx devsite init`. It stores the secret again, \
                so only devsite.app reads it with no prompt.
                """,
                hasStep: true,
            )
        case .missing:
            .red(
                .tailscaleSecret, secretLabel,
                "no secret",
                fix: """
                run `bunx devsite init`. \
                It asks for a Tailscale OAuth client secret and tells you where to create one.
                """,
                hasStep: true,
            )
        }
    }

    /// The secret the route calls need: nil when the Keychain holds none uninstall can read; this binary alone reads the one devsite.app stored; one stored before #180 trusts `security`, which reads it with no prompt.
    func routeSecret() -> RouteSecret? {
        switch secretState() {
        case .missing:
            return nil
        case .devsiteApp, .unreadable:
            return .storedByApp
        case .anyProgram:
            let read = exec("security", secretReadArgs, seconds: TimeLimit.prompt)
            return read.status == 0 && !read.out.isEmpty ? .readBySecurity(read.out) : nil
        }
    }
}

extension Context {
    /// devsite.app reads the secret from stdin, so it never shows in the process list. devsite.app replaces an item it stored; one stored before #180, which it may not delete (its exit 1), `security` deletes first, but only once the Keychain is unlocked, so a secret read from the Keychain is never deleted while nothing can store it again. Over SSH the login Keychain is locked, and `security unlock-keychain` asks for its password in the terminal (#122). When devsite.app still fails, `security` stores the secret the old way, so the user keeps it.
    private func storeSecret(_ secret: String) throws(StepFailure) -> Bool {
        let store = { exec(appNode, ["store-secret"], input: "\(secret)\n", seconds: TimeLimit.prompt) }
        var stored = store()
        if stored.status == keychainLockedStatus {
            write("  The login Keychain is locked; `security unlock-keychain` asks for your login password.\n")
            _ = runInTerminal("security", ["unlock-keychain"])
            stored = store()
        }
        guard stored.status != keychainLockedStatus else {
            throw StepFailure("the login Keychain is still locked, so the secret was not stored; nothing changed")
        }
        if stored.status != 0 {
            _ = exec("security", ["delete-generic-password"] + secretArgs, seconds: TimeLimit.prompt)
            stored = store()
        }
        if stored.status == 0, case .devsiteApp = secretState() {
            return true
        }
        _ = exec("security", ["delete-generic-password"] + secretArgs, seconds: TimeLimit.prompt)
        // `security -i` reads its command from stdin, so the secret stays out of the process list.
        let line = shellLine(["add-generic-password"] + secretArgs + ["-w", secret])
        _ = exec("security", ["-i"], input: "\(line)\n", seconds: TimeLimit.prompt)
        return false
    }

    private func storeOrFail(_ secret: String) throws(StepFailure) {
        guard try storeSecret(secret) else { throw StepFailure(storeFailed) }
        write("  Stored in the login Keychain.\n")
    }

    /// Tailscale hands a new route to each device within seconds, and the checks at the end of the run read it there.
    private func waitForRoute(_ ip: String) async {
        let wait = env.devsite.routeWait ?? 10
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if case .thisMachine = readSplitDns(ip) {
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// The node reads the route as soon as the setup asks, so the setup says at once which machine it names.
    func reportRoute() async {
        guard let answer = await httpSend("\(nodeUrl)/route", method: "POST", body: nil, headers: [:], seconds: 15),
              let route = try? JSONDecoder().decode(RouteState.self, from: answer.body)
        else {
            write("  The devsite node did not answer; its log: \(nodeLog)\n")
            return
        }
        switch route {
        case let .main(ip):
            await waitForRoute(ip)
            write("  The split DNS route for .internal names this machine (\(ip)).\n")
        case let .follower(machine, ip):
            // A route to a device that is no machine of this user names only its IP.
            write(machine == ip
                ? """
                  The split DNS route for .internal names \(ip), which is none of your machines; this machine takes \
                it over in about 6 s if no node answers there.\n
                """
                : """
                  The split DNS route for .internal names \(machine) (\(ip)); another machine takes it over when \
                \(machine) goes.\n
                """)
        case .noSecret:
            write("  The devsite node reads no secret from the login Keychain; its log: \(nodeLog)\n")
        case let .unknown(why):
            write(
                "  The devsite node did not write the route: \(why). Its log: \(nodeLog)\n",
            )
        }
    }

    /// piped: the secret from `--tailscale-secret -`, stored before the root steps and reported after them, since the node takes the route only once dnsmasq answers. With none, a manual step asks for it at a prompt that shows nothing typed. terminal: where that prompt reads.
    func secretSteps(_ needed: Set<CheckId>, _ state: SecretState, piped: String?, terminal: Int32?) -> [Step] {
        if let piped {
            return [Step(text: secretStep, fixes: [.tailscaleSecret], action: .run { try storeOrFail(piped) })]
        }
        guard needed.contains(.tailscaleSecret) else { return [] }
        if [.missing, .unreadable].contains(state) {
            let ask = Step(
                text: secretStep,
                details: [
                    "Create a Tailscale OAuth client: \(trustCredentialsUrl)",
                    "Choose Credential, then OAuth, then tick Write next to DNS.",
                    "Don't forget to back up the secret. Tailscale won't show it again.",
                ],
                fixes: [.tailscaleSecret],
                action: .manual { try await askForSecret(terminal) },
            )
            return [ask]
        }
        let move = Step(
            text: "store the Tailscale OAuth client secret again, so only devsite.app reads it with no prompt",
            fixes: [.tailscaleSecret],
            action: .run {
                // `security` reads the old item with no prompt, because the item trusts it.
                let old = exec(
                    "security",
                    secretReadArgs,
                    seconds: TimeLimit.prompt,
                )
                guard old.status == 0, !old.out.isEmpty else { throw StepFailure(storeFailed) }
                try storeOrFail(old.out)
                await reportRoute()
            },
        )
        return [move]
    }

    private func askForSecret(_ terminal: Int32?) async throws {
        let skipped = "  Skipped. This machine won't write the .internal route until you add the secret.\n"
        guard let terminal else {
            write(skipped)
            return
        }
        while true {
            guard let secret = readHidden("Tailscale OAuth client secret: ", terminal: terminal), !secret.isEmpty
            else {
                write(skipped)
                return
            }
            if isOauthSecret(secret) {
                try storeOrFail(secret)
                await reportRoute()
                return
            }
            write("  That doesn't look like an OAuth client secret. It should start with tskey-client-.\n")
        }
    }

    /// Runs after the root steps, and after the route's deletion, which needs the secret; nil with none stored.
    func removeSecretStep() -> Step? {
        if case .missing = secretState() {
            return nil
        }
        return Step(
            text: "delete the Tailscale OAuth client secret from the login Keychain", details: [secretItem], fixes: [],
            action: .afterRoot {
                let deleted = exec(
                    "security", ["delete-generic-password"] + secretArgs, seconds: TimeLimit.prompt,
                )
                guard deleted.status == 0 else {
                    throw StepFailure("`security` could not delete the secret from the login Keychain")
                }
            },
        )
    }
}

extension Context {
    /// The line `doctor` prints above the checks.
    func describe(_ state: SecretState) -> String {
        let missing = if case .missing = state { " (not stored)" } else { "" }
        return "Tailscale secret: \(secretItem)\(missing)"
    }

    func printOauthClientNote() {
        write("\n\(paint(.dim, """
        Tailscale does not let devsite's secret delete the Tailscale OAuth client. Once no machine runs devsite, \
        delete the client on the Trust credentials page: \(trustCredentialsUrl)
        """))\n")
    }
}
