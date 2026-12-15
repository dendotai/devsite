// The setup's CA steps: the root import of `--ca -`, the Caddy restart that serves it, the trust of the root in the System keychain, and the per-phone steps after the trust or a replaced root.
import DevsiteMachine
import DevsiteSteps

/// A root from `--ca -` that differs from the one in Caddy's storage; replaces: the old root's description, nil for a storage with none.
struct CaImport {
    let root: CaRoot
    let storageRoot: String
    let replaces: String?
}

/// What macOS prints when no one at the machine's screen can approve a change to certificate trust, as over SSH (#122).
private let noInteraction = "no user interaction was possible"
let atTheScreen = "Open devsite.app at this machine's screen"

/// The trust step, and the file its command writes `refused` into when macOS refuses the trust for no user interaction.
struct TrustStep {
    let step: Step
    let refusedMarker: String
}

extension Context {
    /// The refusal of a root `--ca -` cannot import, or nil.
    func caImportRefusal(_ install: KnownInstall, _ storage: Storage, manual: Bool) -> String? {
        guard storage.root != nil else { return "devsite cannot read Caddy's storage (\(storage.source))" }
        if install.user == .root {
            return "init --ca imports only into a Caddy that runs as you; this one runs as root"
        }
        if install.running != nil, install.manager != "brew services", !manual {
            return """
            Caddy runs under \(install.manager ?? "a service manager devsite does not know"), which init cannot \
            restart: stop Caddy, run init --ca - again, then start Caddy; or set caddy.run to "manual" in \
            \(settingsFile) to restart Caddy yourself
            """
        }
        return nil
    }

    /// nil when the storage already holds this root.
    func planCaImport(_ root: CaRoot, _ storageRoot: String) -> CaImport? {
        let current = readText(rootCrt(in: storageRoot)).flatMap(firstCertificateDer)
        guard current != root.der else { return nil }
        let replaces = current.map { der in
            describeRoot(der, name: certificateName(der))
        }
        return CaImport(root: root, storageRoot: storageRoot, replaces: replaces)
    }

    func importStep(_ change: CaImport) -> Step {
        let name = change.root.described
        let run = StepAction.run { try importCaRoot(change.root, into: change.storageRoot) }
        guard let replaces = change.replaces else {
            return Step(
                text: "put the imported CA root into Caddy's storage", details: ["\(name), in \(change.storageRoot)"],
                fixes: [], action: run,
            )
        }
        return Step(
            text: "replace Caddy's CA root",
            details: [
                "replaces \(replaces) with \(name), in \(change.storageRoot)",
                "deletes the intermediate and the certificates the old root signed; "
                    + "Caddy signs new ones at the next visit",
                "a phone or browser that trusts only the old root needs the new one: init prints the phone's steps",
            ],
            fixes: [], action: run,
        )
    }

    /// A reload makes a new intermediate but keeps serving the certificates Caddy holds in memory, so only a restart serves the imported root.
    func restartStep(_ install: KnownInstall, manual: Bool) -> Step {
        if manual {
            return Step(
                text: "restart Caddy yourself, so it serves certificates from the imported root",
                details: ["\(manualNote("caddy.run")), so init does not restart it"], fixes: [],
                action: .handed("restart Caddy: a reload keeps serving the certificates Caddy holds in memory"),
            )
        }
        return Step(text: "restart Caddy, so it serves certificates from the imported root", fixes: [], action: .run {
            try await restartCaddy(failure: """
            Caddy did not answer within \(formatSeconds(adminWait)) s of its restart. See \
            \(install.log ?? "Caddy's log"), then pipe the root into `bunx devsite init --ca -` again: it \
            restarts Caddy.
            If you run Caddy another way, set caddy.run to "manual" in \(settingsFile), restart Caddy that way, \
            then run `bunx devsite doctor`.
            """)
        })
    }

    /// Restarts Homebrew's Caddy and waits for its admin API; failure: the step's message when Caddy does not answer.
    func restartCaddy(failure: String) async throws {
        guard runInTerminal("brew", ["services", "restart", "caddy"]) == 0, await waitForCaddyAdmin() else {
            throw StepFailure(failure)
        }
    }

    /// Trusts the root as #122 ran it at the machine's screen; `caddy trust` reports only "exit status 1" (smallstep/truststore's CmdError), so the setup could not tell a refusal over SSH from another failure. rootFile: the root in Caddy's storage, when the plan reads it there; a fresh machine has none until Caddy starts, so the command then asks Caddy's admin API, which makes the CA, as `caddy trust` does.
    func trustStep(rootFile: String?, _ temps: TempFiles) -> TrustStep {
        let marker = temps.write("")
        let fetched = temps.write("")
        let keychain = "/Library/Keychains/System.keychain"
        let script = """
        f=$1; [ -s "$f" ] || { f=$2; curl -s \(shellQuote("\(adminBase)/pki/ca/local")) \
        | /usr/bin/plutil -extract root_certificate raw -o "$f" - \
        || { echo "Caddy's admin API gave no CA root" >&2; exit 1; }; }
        out=$(security add-trusted-cert -d -r trustRoot -k \(keychain) "$f" 2>&1); status=$?
        [ -n "$out" ] && printf '%s\\n' "$out" >&2
        case $out in *\(shellQuote(noInteraction))*) echo refused > "$3" ;; esac
        exit $status
        """
        let shown = "sudo security add-trusted-cert -d -r trustRoot -k \(keychain) "
            + (rootFile ?? "<the CA root Caddy's admin API gives>")
        let command = RootCommand(["sh", "-c", script, "sh", rootFile ?? "", fetched, marker], shown: shown)
        return TrustStep(
            step: Step(text: "trust Caddy's local CA", fixes: [.caddyTrust], action: .root([command])),
            refusedMarker: marker,
        )
    }

    /// The trust step as Next steps names it, once macOS refused it for no one at the machine's screen.
    func trustHanded(_ step: Step) -> Step {
        Step(
            text: step.text, details: ["macOS changes certificate trust only for someone at this machine's screen"],
            fixes: [.caddyTrust], action: .handed(atTheScreen),
        )
    }

    /// A phone trusts the CA once, so the steps show only on the run that set the CA up. With no root file in the storage, the running Caddy may still hand its root over.
    func printPhoneSteps(_ storage: Storage) async {
        let phoneRoot = "\(supportDir)/caddy-root.crt"
        var caRoot = await caRootFile(storage, fallback: phoneRoot)
        if let file = caRoot, !exists(file) {
            caRoot = await caRootFile(
                Storage(root: nil, source: storage.source, fromConfig: false),
                fallback: phoneRoot,
            )
        }
        let rootLine = caRoot.map { "      \($0)" } ?? """
              Caddy makes its CA when it first serves a project; then save it with \
        `curl -s \(adminBase)/pki/ca/local | jq -r .root_certificate > caddy-root.crt`
        """
        write("""

        Manual, per-device (one-time — can't be automated from here):
          - On each phone: install and trust the CA root, then open a project at https://<name>.internal
        \(rootLine)
              (iOS: install the profile, then turn it on in Settings → General → About →
               Certificate Trust Settings.)

        """)
    }
}
