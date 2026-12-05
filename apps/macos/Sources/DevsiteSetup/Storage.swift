// The storage Caddy already uses, so devsite never moves Caddy to a new CA the user's devices do not trust: the user's own `storage` line, else the running Caddy's data dir, else the data dir Caddy starts with.
import Foundation

/// root is nil when devsite cannot read the storage: a kind other than file_system, or a running Caddy whose environment ps does not show (one of another user). fromConfig is true when the config names the storage, so the setup writes no pin.
struct Storage {
    let root: String?
    let source: String
    let fromConfig: Bool
}

private let adminSeconds = 2.0

extension Context {
    /// DEVSITE_CADDY_ADMIN points the admin API at a test's stand-in.
    var adminBase: String {
        env["DEVSITE_CADDY_ADMIN"] ?? "http://localhost:2019"
    }

    /// Caddy's admin API answers 403 to a request whose Origin header it does not expect; the pinned header passes its origin check.
    func caddy(_ path: String) async -> HttpAnswer? {
        await httpGet("\(adminBase)\(path)", headers: ["Origin": adminBase], seconds: adminSeconds)
    }

    func findStorage(_ install: KnownInstall) async -> Storage {
        if let configured = await configuredStorage(install) {
            return configured
        }
        if let running = install.running {
            let source = "the running Caddy's data dir"
            guard let root = runningDataDir(running.pid) else {
                return Storage(root: nil, source: "\(source): Caddy runs as \(running.user)", fromConfig: false)
            }
            return Storage(root: root, source: source, fromConfig: false)
        }
        // A stopped Homebrew Caddy is started with `brew services`, whose formula sets XDG_DATA_HOME to <prefix>/var/lib.
        if case let .homebrew(prefix) = install.kind {
            return Storage(
                root: "\(prefix)/var/lib/caddy", source: "the data dir `brew services` gives Caddy", fromConfig: false,
            )
        }
        return Storage(
            root: "\(home)/Library/Application Support/Caddy", source: "Caddy's default",
            fromConfig: false,
        )
    }

    private func configuredStorage(_ install: KnownInstall) async -> Storage? {
        switch install.config {
        case let .caddyfile(path):
            return fromCaddyfile(readText(path) ?? "")
        case let .json(path):
            guard let data = FileManager.default.contents(atPath: path),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return fromJson(json["storage"], source: "the JSON config's storage")
        case .api:
            guard let answer = await caddy("/config/storage"), answer.succeeded else { return nil }
            return fromJson(answer.json(), source: "the live config's storage")
        }
    }

    /// Caddy's AppDataDir (storage.go): $XDG_DATA_HOME/caddy, else $HOME/Library/Application Support/Caddy on macOS. ps shows the environment only of the user's own processes.
    private func runningDataDir(_ pid: Int) -> String? {
        let environment = exec("ps", ["-E", "-ww", "-o", "command=", "-p", String(pid)])
        guard environment.status == 0 else { return nil }
        if let xdg = environment.out.firstMatch(of: /(?:^|\s)XDG_DATA_HOME=(\S+)/) {
            return "\(xdg.1)/caddy"
        }
        return environment.out.firstMatch(of: /(?:^|\s)HOME=(\S+)/).map { "\($0.1)/Library/Application Support/Caddy" }
    }

    /// The CA root file of the storage; for a storage devsite cannot read, the running Caddy's root written to `fallback`, because `security verify-cert` needs a file.
    func caRootFile(_ storage: Storage, fallback: String) async -> String? {
        if let root = storage.root {
            return rootCrt(in: root)
        }
        guard let answer = await caddy("/pki/ca/local"), answer.succeeded,
              let pem = (answer.json() as? [String: Any])?["root_certificate"] as? String else { return nil }
        try? FileManager.default.createDirectory(
            atPath: (fallback as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
        )
        guard (try? pem.write(toFile: fallback, atomically: true, encoding: .utf8)) != nil else { return nil }
        return fallback
    }
}

func rootCrt(in storageRoot: String) -> String {
    "\(storageRoot)/pki/authorities/local/root.crt"
}

private func fromCaddyfile(_ text: String) -> Storage? {
    let source = "the Caddyfile's storage line"
    let block = text.firstMatch(
        of: /^\s*storage\s+file_system\s*\{[^}]*?^\s*root\s+"?([^"\n]+?)"?\s*$/.anchorsMatchLineEndings(),
    )
    let line = text.firstMatch(of: /^\s*storage\s+file_system\s+"?([^"{\s][^"\n]*?)"?\s*$/.anchorsMatchLineEndings())
    if let root = block?.1 ?? line?.1 {
        return Storage(root: String(root), source: source, fromConfig: true)
    }
    if let kind = text.firstMatch(of: /^\s*storage\s+(\S+)/.anchorsMatchLineEndings())?.1 {
        return Storage(root: nil, source: "\(source), storage \(kind)", fromConfig: true)
    }
    return nil
}

private func fromJson(_ value: Any?, source: String) -> Storage? {
    guard let storage = value as? [String: Any] else { return nil }
    let module = storage["module"] as? String
    if module == "file_system", let root = storage["root"] as? String {
        return Storage(root: root, source: source, fromConfig: true)
    }
    return Storage(root: nil, source: "\(source), storage \(module ?? "undefined")", fromConfig: true)
}
