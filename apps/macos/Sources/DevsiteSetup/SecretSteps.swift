// The setup's Tailscale secret steps (#110, #180): the OAuth client secret (`dns` scope) that lets the devsite node write the split DNS route. devsite.app stores it in the login Keychain, so only devsite.app reads it with no prompt; the user keeps a copy in their secret store.
import DevsiteMachine
import DevsiteNode
import Foundation

/// Tailscale prints an OAuth client secret as `tskey-client-<client ID>-<secret>`.
func isOauthSecret(_ text: String) -> Bool {
    text.wholeMatch(of: /tskey-client-[A-Za-z0-9]+-[A-Za-z0-9]+/) != nil
}

let trustCredentialsUrl = "https://console.tailscale.com/admin/settings/trust-credentials"

private let secretStep = """
store the Tailscale OAuth client secret in the login Keychain, so the devsite node writes the split DNS route
"""
private let storeFailed = """
devsite.app could not store the secret, so it stays in the login Keychain the old way, which any program reads
"""
/// The exit status of devsite.app's `store-secret` for a locked login Keychain.
public let keychainLockedStatus: Int32 = 3

/// What the node's `POST /route` answers (apps/macos/Sources/DevsiteNode/MainMachine.swift).
private struct RouteAnswer: Decodable {
    let role: String
    let ip: String?
    let machine: String?
    let why: String?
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
              let route = try? JSONDecoder().decode(RouteAnswer.self, from: answer.body)
        else {
            write("  The devsite node did not answer; its log: \(nodeLog)\n")
            return
        }
        switch route.role {
        case "main":
            let ip = route.ip ?? ""
            await waitForRoute(ip)
            write("  The split DNS route for .internal names this machine (\(ip)).\n")
        case "follower":
            let (machine, ip) = (route.machine ?? "", route.ip ?? "")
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
        case "no-secret":
            write("  The devsite node reads no secret from the login Keychain; its log: \(nodeLog)\n")
        default:
            write(
                "  The devsite node did not write the route: \(route.why ?? "no reason given"). Its log: \(nodeLog)\n",
            )
        }
    }

    /// piped: the secret from `--tailscale-secret -`, stored before the root steps and reported after them, since the node takes the route only once dnsmasq answers. With none, a manual step asks for it at a prompt that shows nothing typed. terminal: where that prompt reads.
    func secretSteps(_ repairs: Set<Repair>, piped: String?, terminal: Int32?) -> [Step] {
        if let piped {
            return [Step(text: secretStep, repair: .tailscaleSecret, action: .run { try storeOrFail(piped) })]
        }
        if repairs.contains(.tailscaleSecret) {
            let ask = Step(
                text: secretStep,
                details: [
                    "Create a Tailscale OAuth client: \(trustCredentialsUrl)",
                    "Choose Credential, then OAuth, then tick Write next to DNS.",
                    "Don't forget to back up the secret. Tailscale won't show it again.",
                ],
                repair: .tailscaleSecret,
                action: .manual { try await askForSecret(terminal) },
            )
            return [ask]
        }
        if repairs.contains(.limitSecret) {
            let move = Step(
                text: "store the Tailscale OAuth client secret again, so only devsite.app reads it with no prompt",
                repair: .limitSecret,
                action: .run {
                    // `security` reads the old item with no prompt, because the item trusts it.
                    let old = exec(
                        "security",
                        ["find-generic-password"] + secretArgs + ["-w"],
                        seconds: TimeLimit.prompt,
                    )
                    guard old.status == 0, !old.out.isEmpty else { throw StepFailure(storeFailed) }
                    try storeOrFail(old.out)
                    await reportRoute()
                },
            )
            return [move]
        }
        return []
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
}
