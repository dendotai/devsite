// Caddy's admin API: the live config the checks and the plan read, the requests that change it, and the wait for a Caddy that starts.
import DevsiteMachine
import DevsiteSteps
import Foundation

private let adminSeconds = 2.0
private let adminWaitSeconds = 5.0

extension Context {
    var adminBase: String {
        caddyAdminUrl(env)
    }

    var adminWait: Double {
        env.devsite.caddyWait ?? adminWaitSeconds
    }

    /// Caddy's admin API answers 403 to a request whose Origin header it does not expect; the pinned header passes its origin check.
    func caddy(_ path: String) async -> HttpAnswer? {
        await caddy(path, seconds: adminSeconds)
    }

    private func caddy(_ path: String, seconds: Double) async -> HttpAnswer? {
        await httpGet("\(adminBase)\(path)", headers: ["Origin": adminBase], seconds: seconds)
    }

    /// The live config, for the requests planned against it: .null for a Caddy with no config yet, nil when the admin API does not answer.
    func readLiveConfig() async -> Json? {
        guard let answer = await caddy("/config/"), answer.succeeded else { return nil }
        return Json.parse(answer.body) ?? .null
    }

    /// Starting the service returns before the new Caddy listens, and the checks after the run need its admin API. Any HTTP answer means the listener is up.
    func waitForCaddyAdmin() async -> Bool {
        let deadline = Date().addingTimeInterval(adminWait)
        while true {
            if await caddy("/config/", seconds: 0.5) != nil {
                return true
            }
            if Date() >= deadline {
                return false
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Inside the one sudo call the setup cannot wait in its own process, so the shell waits for the admin API as waitForCaddyAdmin does: any HTTP answer means the listener is up.
    func waitForAdminCommand() -> RootCommand {
        let seconds = formatSeconds(adminWait)
        let stop = """
        the Caddy service did not start within \(seconds) s. If you run Caddy another way, set caddy.run to \
        "manual" in \(settingsFile), start Caddy that way, then run `bunx devsite init` again.
        """
        let tries = Int((adminWait * 10).rounded())
        let script = """
        i=0; until curl -so /dev/null \(adminBase)/config/; do i=$((i+1)); \
        [ $i -ge \(tries) ] && { echo \(shellQuote(stop)) >&2; exit 1; }; sleep 0.1; done
        """
        return RootCommand(["sh", "-c", script], shown: "wait up to \(seconds) s for Caddy's admin API")
    }

    func sendOps(_ requests: [AdminOp]) async throws(StepFailure) {
        for request in requests {
            let deletes = request.method == "DELETE"
            let answer = await httpSend(
                "\(adminBase)\(request.path)", method: request.method,
                body: deletes ? nil : Data(request.body.stringify(indent: nil).utf8),
                headers: deletes ? ["Origin": adminBase] : ["Origin": adminBase, "content-type": "application/json"],
                seconds: 10,
            )
            guard let answer, answer.succeeded else {
                let why = answer.map { answer in
                    let body = String(bytes: answer.body, encoding: .utf8) ?? ""
                    return "HTTP \(answer.status): \(body.trimmingCharacters(in: .whitespacesAndNewlines))"
                } ?? "no answer"
                throw StepFailure("Caddy's admin API refused \(request.method) \(request.path) (\(why))")
            }
        }
    }
}
