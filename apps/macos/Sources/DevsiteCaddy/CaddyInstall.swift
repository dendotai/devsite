// The install seam: where this machine's Caddy lives and how it runs, so the setup and `doctor` never assume one install. This file knows the Homebrew kind; another kind with no config file it can find (no caddy.config setting, no running Caddy's --config) stops the setup with a message that names the caddy.config setting.
import DevsiteMachine
import DevsiteSteps
import Foundation

struct CaddyProcess {
    let pid: Int
    let ppid: Int
    let user: String
    let binary: String
    let config: String?
    let adapter: String?
    /// `caddy run --resume` loads the config Caddy saved last (autosave.json) in place of --config.
    let resume: Bool
}

/// caddyfile and json: a config file, json for any format other than a Caddyfile, which Caddy loads as JSON. api: no config file, the config came through the admin API.
enum CaddyConfig {
    case caddyfile(String)
    case json(String)
    case api

    var path: String? {
        switch self {
        case let .caddyfile(path), let .json(path): path
        case .api: nil
        }
    }

    var caddyfilePath: String? {
        if case let .caddyfile(path) = self {
            return path
        }
        return nil
    }
}

enum InstallKind {
    case homebrew(prefix: String)
    /// A kind devsite does not know, with its config from the caddy.config setting or the running Caddy's --config.
    case other
}

package struct KnownInstall {
    let kind: InstallKind
    let installed: Bool
    let config: CaddyConfig
    let configSource: String
    let devsiteDir: String
    let log: String?
    let running: CaddyProcess?
    let manager: String?
    let user: CaddyUser
    let userSource: String
}

enum CaddyInstall {
    case unknown(why: String)
    case known(KnownInstall)
}

extension Context {
    /// `caddy run` is the process every way of starting Caddy leaves behind (`caddy start` forks one). ps joins argv with spaces, so --config is read up to the next flag, which keeps a path with spaces whole.
    func findCaddyProcess() -> CaddyProcess? {
        let processes = exec("ps", ["-axo", "pid=,ppid=,user=,args="], seconds: TimeLimit.read)
        guard processes.status == 0 else { return nil }
        for line in processes.out.split(separator: "\n") {
            let row = line.trimmingCharacters(in: .whitespaces)
            guard let match = row.wholeMatch(of: /(\d+)\s+(\d+)\s+(\S+)\s+(.+)/) else { continue }
            let args = String(match.4)
            let words = args.split(whereSeparator: \.isWhitespace)
            let binary = words.first.map(String.init) ?? ""
            guard binary.wholeMatch(of: /(?:.*\/)?caddy/) != nil, words.count > 1, words[1] == "run" else { continue }
            let config = args.firstMatch(of: /\s--config[= ](.+?)(?=\s--|$)/)
                .map { $0.1.trimmingCharacters(in: .whitespaces) }
            return CaddyProcess(
                pid: Int(match.1) ?? 0, ppid: Int(match.2) ?? 0, user: String(match.3), binary: binary,
                config: config, adapter: args.firstMatch(of: /\s--adapter[= ](\S+)/).map { String($0.1) },
                resume: args.contains(/\s--resume(?:=true)?(?:\s|$)/),
            )
        }
        return nil
    }

    func findCaddy(_ settings: Settings) -> CaddyInstall {
        let prefix = brewPrefix(env)
        let process = findCaddyProcess()
        // Homebrew links every formula it installed at <prefix>/opt/<formula>; its bin/caddy and the Cellar binary resolve to the same file. A caddy put under the prefix by hand (on Intel, /usr/local/bin) has no opt link.
        let formula = prefix.flatMap { realpath("\($0)/opt/caddy/bin/caddy") }
        // A bare `caddy` in argv came from PATH, so it is Homebrew's when the PATH caddy under the prefix is.
        func fromBrew(_ binary: String) -> Bool {
            guard let formula, let prefix else { return false }
            return realpath(binary == "caddy" ? "\(prefix)/bin/caddy" : binary) == formula
        }
        let homebrewPrefix = process.map { fromBrew($0.binary) } ?? true ? prefix : nil

        let config: CaddyConfig
        let configDir: String
        if let file = settings.caddyConfig ?? process?.config {
            let adapter = settings.caddyConfig == nil ? process?.adapter : nil
            config = isCaddyfile(file, adapter: adapter) ? .caddyfile(file) : .json(file)
            configDir = (file as NSString).deletingLastPathComponent
        } else if let homebrewPrefix {
            config = process == nil ? .caddyfile("\(homebrewPrefix)/etc/Caddyfile") : .api
            configDir = "\(homebrewPrefix)/etc"
        } else {
            let why = process.map { "Caddy runs from \($0.binary), which is not Homebrew's Caddy, with no --config" }
                ?? "Homebrew is not on this machine"
            return .unknown(why: why)
        }

        let service = homebrewPrefix != nil && process != nil ? caddyBrewService(env) : nil
        return .known(KnownInstall(
            kind: homebrewPrefix.map { .homebrew(prefix: $0) } ?? .other,
            installed: process != nil || formula != nil || homebrewPrefix == nil,
            config: config,
            configSource: describeConfigSource(settings, process, config),
            devsiteDir: "\(configDir)/devsite.d",
            log: service?.log ?? homebrewPrefix.map { "\($0)/var/log/caddy.log" },
            running: process,
            manager: serviceManager(process, service),
            user: settings.caddyUser ?? (process?.user == "root" ? .root : .user),
            userSource: userSource(settings, process),
        ))
    }

    private func describeConfigSource(_ settings: Settings, _ process: CaddyProcess?, _ config: CaddyConfig) -> String {
        if settings.caddyConfig != nil {
            "the caddy.config setting"
        } else if let process {
            config.path == nil
                ? "Caddy runs (pid \(process.pid)) with no --config, so its config came through the admin API"
                : "the running Caddy's --config"
        } else {
            "Homebrew's default"
        }
    }

    private func serviceManager(_ process: CaddyProcess?, _ service: BrewService?) -> String? {
        process.map { process in
            if service?.pid == process.pid {
                "brew services"
            } else if process.ppid == 1 {
                "launchd"
            } else {
                "a foreground process (pid \(process.pid))"
            }
        }
    }

    private func userSource(_ settings: Settings, _ process: CaddyProcess?) -> String {
        if settings.caddyUser != nil {
            "the caddy.user setting"
        } else {
            process != nil ? "the running Caddy" : "devsite's default"
        }
    }

    func unknownFix() -> String {
        "set caddy.config to the path of your main Caddy config in \(settingsFile)"
    }
}

/// Caddy's own rule (cmd/main.go, isCaddyfile): the caddyfile adapter by flag, or with no adapter a file named Caddyfile* or *.caddyfile; any other file loads as JSON.
private func isCaddyfile(_ config: String, adapter: String?) -> Bool {
    if let adapter {
        return adapter == "caddyfile"
    }
    let base = (config as NSString).lastPathComponent.lowercased()
    if base.hasSuffix(".json") {
        return false
    }
    return base.hasPrefix("caddyfile") || base.hasSuffix(".caddyfile")
}

func describeKind(_ install: KnownInstall) -> String {
    switch install.kind {
    case let .homebrew(prefix): "Homebrew at \(prefix)"
    case .other: "an install devsite does not know"
    }
}

extension KnownInstall {
    /// The directory of the main Caddy config, which holds devsite.d.
    var caddyDir: String {
        (devsiteDir as NSString).deletingLastPathComponent
    }
}

/// Caddy's install with the storage devsite found for it.
package enum FoundCaddy {
    case unknown(why: String)
    case known(KnownInstall, Storage)

    /// Homebrew's prefix, when its Caddy is the one devsite found or the one the setup installs: only that Caddy gets devsite's firewall watcher, so one run of the setup on a machine with no Caddy also writes the watcher.
    package var homebrewPrefix: String? {
        guard case let .known(install, _) = self, case let .homebrew(prefix) = install.kind else { return nil }
        return prefix
    }
}

package extension Context {
    func findCaddyAndStorage(_ settings: Settings) async -> FoundCaddy {
        switch findCaddy(settings) {
        case let .unknown(why): .unknown(why: why)
        case let .known(install): await .known(install, findStorage(install))
        }
    }

    /// The install after a run, which can install and start Caddy; one that then reads as unknown keeps the one the plan was made for.
    func findCaddyAndStorage(_ settings: Settings, after plan: CaddyPlan?) async -> FoundCaddy {
        let found = await findCaddyAndStorage(settings)
        guard case .unknown = found, let plan else { return found }
        return await .known(plan.install, findStorage(plan.install))
    }

    /// The lines `doctor` prints above the checks.
    func describe(_ caddy: FoundCaddy) -> [String] {
        switch caddy {
        case let .unknown(why):
            return ["Caddy: an install devsite does not know (\(why))"]
        case let .known(install, storage):
            var lines = [
                "Caddy: \(describeKind(install))",
                "Caddy config: \(install.config.path ?? "none") (\(install.configSource))",
            ]
            if let caddyfile = install.config.caddyfilePath {
                let (first, last) = backups(caddyfile)
                lines.append("devsite's Caddy config: \(install.devsiteDir)")
                lines.append("Caddyfile backups: \([first, last].map(pathOrNotWritten).joined(separator: ", "))")
            }
            let manager = install.manager
                ?? (install.installed ? "none, Caddy does not run" : "none, Caddy is not installed")
            return lines + [
                "Caddy log: \(install.log ?? "unknown")",
                "Service manager: \(manager)",
                "Runs as: \(install.user == .root ? "root" : "you") (\(install.userSource))",
                "Caddy storage: \(storage.root ?? "not read by devsite") (\(storage.source))",
            ]
        }
    }
}
