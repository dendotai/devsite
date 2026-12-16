// What `--ca -` and `--tailscale-secret -` pipe into the setup.
import DevsiteCaddy
import DevsiteSteps
import Foundation

struct Piped {
    var caRoot: CaRoot?
    var secret: String?
}

extension Context {
    /// Reads stdin for `--ca -` or `--tailscale-secret -`; a keyboard there has nothing to pipe, so the setup stops rather than wait.
    func readPiped(_ options: SetupOptions) throws -> Piped {
        guard let flag = options.pipedFlag else { return Piped() }
        if stdinIsTerminal() {
            throw StopError(flag == "--ca"
                ? """
                --ca - reads the CA root from standard input: pipe it in, \
                as `devsite ca export` on another machine prints it
                """
                : """
                --tailscale-secret - reads the secret from standard input. \
                Pipe it in, for example from your password manager's command line.
                """)
        }
        let text = String(bytes: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if flag == "--ca" {
            switch parseCaRoot(text) {
            case let .success(root): return Piped(caRoot: root)
            case let .failure(error): throw StopError("\(error.message); nothing changed.")
            }
        }
        let secret = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOauthSecret(secret) else {
            throw StopError("""
            standard input needs one Tailscale OAuth client secret, which starts with tskey-client-; nothing changed.
            """)
        }
        return Piped(secret: secret)
    }
}
