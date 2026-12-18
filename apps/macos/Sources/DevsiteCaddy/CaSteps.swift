// The setup's CA steps: the root import of `--ca -`, the trust of the root in the System keychain, and the per-phone steps after the trust or a replaced root; and the question of `uninstall` about that trust. CaddySteps.swift decides their place among Caddy's steps.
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
private let atTheScreen = "Open devsite.app at this machine's screen"

/// The trust step, and the file its command writes `refused` into when macOS refuses the trust for no user interaction.
struct TrustStep {
    let step: Step
    let refusedMarker: String
}

extension Context {
    /// The refusal of a root `--ca -` cannot import, or nil.
    private func caImportRefusal(_ install: KnownInstall, _ storage: Storage, manual: Bool) -> String? {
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

    /// nil when the storage already holds this root; the refusal stops the setup before it prints anything.
    func planCaImport(_ root: CaRoot, _ plan: CaddyPlan) throws(StopError) -> CaImport? {
        if let refusal = caImportRefusal(plan.install, plan.storage, manual: plan.manual) {
            throw StopError("\(refusal); nothing changed.")
        }
        guard let storageRoot = plan.storage.root else { return nil }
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

    /// Trusts the root as #122 ran it at the machine's screen; `caddy trust` reports only "exit status 1" (smallstep/truststore's CmdError), so the setup could not tell a refusal over SSH from another failure. rootFile: the root in Caddy's storage, when the plan reads it there; a fresh machine has none until Caddy starts, so the command then asks Caddy's admin API, which makes the CA, as `caddy trust` does.
    func trustStep(rootFile: String?, _ temps: TempFiles) -> TrustStep {
        let marker = temps.write("")
        let fetched = temps.write("")
        let keychain = "/Library/Keychains/System.keychain"
        let script = """
        f=$1; [ -s "$f" ] || { f=$2; curl -s \(shellQuote("\(adminBase)\(caRootApiPath)")) \
        | /usr/bin/plutil -extract \(caRootField) raw -o "$f" - \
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

    /// The root the trust step reads: the imported one, else the one in Caddy's storage; nil on a machine with none yet.
    func rootFileToTrust(_ plan: CaddyPlan) -> String? {
        if let caImport = plan.caImport {
            return rootCrt(in: caImport.storageRoot)
        }
        return plan.storage.root.map(rootCrt(in:)).flatMap { exists($0) ? $0 : nil }
    }

    /// The steps as the checks after the run name them: a trust macOS refused for no one at the machine's screen is a step handed to the user.
    package func stepsAfterRun(_ steps: [Step], _ caddy: CaddySteps) -> [Step] {
        guard caddy.trustRefusedMarker.flatMap(readText)?.hasPrefix("refused") == true else { return steps }
        return steps.map { step in
            guard isTrust(step) else { return step }
            return Step(
                text: step.text,
                details: ["macOS changes certificate trust only for someone at this machine's screen"],
                fixes: [.caddyTrust], action: .handed(atTheScreen),
            )
        }
    }

    private func isTrust(_ step: Step) -> Bool {
        step.fixes.contains(.caddyTrust) && step.isRoot
    }

    /// A phone trusts the CA once, so the steps show only on the run that set the CA up or replaced it; a trust macOS refused waits for the run where it succeeds. steps: the run's, as stepsAfterRun gives them. With no root file in the storage, the running Caddy may still hand its root over.
    package func printPhoneSteps(_ plan: CaddyPlan, after steps: [Step]) async {
        guard steps.contains(where: isTrust) || plan.caImport?.replaces != nil else { return }
        let storage = await findStorage(plan.install)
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
        `curl -s \(adminBase)\(caRootApiPath) | jq -r .\(caRootField) > caddy-root.crt`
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

extension Context {
    /// verify-cert reads the keychain's trust settings and needs no sudo: exit 0 means trusted.
    func isTrusted(_ rootFile: String) -> Bool {
        exec("security", ["verify-cert", "-c", rootFile, "-p", "ssl"], seconds: TimeLimit.slow).status == 0
    }

    func trustItem(_ install: KnownInstall, _ temps: TempFiles) async -> SharedItem? {
        guard let root = await caRootFile(findStorage(install), fallback: temps.write("")), isTrusted(root)
        else { return nil }
        return SharedItem(
            heading: "Caddy's local CA",
            details: [
                "This machine trusts it in the System keychain.",
                "Its files in Caddy's storage stay, so a later init reuses the root your other devices trust.",
            ],
            question: "Stop trusting Caddy's local CA on this machine?",
            defaultYes: false,
            done: "This machine no longer trusts Caddy's local CA.",
            kept: "This machine still trusts Caddy's local CA.",
            run: inTerminalAsRoot(["caddy", "untrust", "--cert", root]),
        )
    }
}
