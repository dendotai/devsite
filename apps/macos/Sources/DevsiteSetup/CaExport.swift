// `devsite ca export`: prints this machine's CA root certificate and key, for the user to pipe into a secret store; writes no file. `bunx devsite ca export` runs it.
import DevsiteCaddy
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
        do {
            try await write(exportCaRoot(readSettings().get()).get())
            return 0
        } catch {
            writeError("\(error.message)\n")
            return 1
        }
    }
}
