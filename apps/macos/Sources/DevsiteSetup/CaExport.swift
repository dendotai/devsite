// `devsite ca export`: prints this machine's CA root certificate and key, for the user to pipe into a secret store; writes no file. `bunx devsite ca export` runs it.
import DevsiteMachine
import DevsiteSteps

/// Prints to the process's stdout and stderr; 1 when there is no root to print.
package func caExportCommand(env: [String: String], cwd: String) async -> Int32 {
    await Context(env: env, cwd: cwd).caExport()
}

extension Context {
    func caExport() async -> Int32 {
        // As root, the export would read root's own Caddy storage when the Caddyfile has no storage line, and print a root no device trusts.
        if refuseRoot("ca export", sudoNote: "it never needs sudo", rerun: "bunx devsite ca export") {
            return 1
        }
        let settings: Settings
        switch readSettings() {
        case let .success(read): settings = read
        case let .failure(error):
            writeError("\(error.message)\n")
            return 1
        }
        let install: KnownInstall
        switch findCaddy(settings) {
        case let .known(found): install = found
        case let .unknown(why):
            writeError("""
            This machine's Caddy is an install devsite does not know: \(why).
            To use it anyway, \(unknownFix()).\n
            """)
            return 1
        }
        let storage = await findStorage(install)
        guard let root = storage.root else {
            writeError("devsite cannot read Caddy's storage (\(storage.source)).\n")
            return 1
        }
        guard let cert = readText(rootCrt(in: root)), let key = readText(rootKey(in: root)) else {
            writeError("""
            Caddy's storage holds no CA root: \(rootKey(in: root)) is missing. Caddy makes one at its first start, \
            or `devsite init --ca -` imports one.\n
            """)
            return 1
        }
        func trimmedEnd(_ text: String) -> String {
            String(text.reversed().drop(while: \.isWhitespace).reversed())
        }
        write("\(trimmedEnd(cert))\n\(trimmedEnd(key))\n")
        return 0
    }
}
