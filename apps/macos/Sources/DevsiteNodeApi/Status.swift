// The answer to `GET /status`: the node writes it, and the setup and `doctor` read it. The npm package holds the same shape in src/node-api.ts, and tests/node-api-samples.json there holds both languages to one.

/// The fields after `projects` are nil from an older node.
package struct Status: Codable, Equatable, Sendable {
    package let version: String
    package let pid: Int
    package let projects: [String: Project]
    /// The program the node runs on.
    package let runtime: String?
    /// Whether a call from this machine to the node on its Tailscale IP gets the node's answer, which the macOS firewall check reads; nil with no Tailscale IP too.
    package let answersOnTailnet: Bool?
    package let tailnetListeners: [TailnetListener]?
    package let route: RouteState?
    /// The name Tailscale gives this machine, which the other machines list it by; nil with no tailnet too.
    package let tailnetName: String?

    /// What a node of this version sends.
    package init(
        version: String, pid: Int, projects: [String: Project], runtime: String, answersOnTailnet: Bool?,
        tailnetListeners: [TailnetListener], route: RouteState, tailnetName: String?,
    ) {
        self.version = version
        self.pid = pid
        self.projects = projects
        self.runtime = runtime
        self.answersOnTailnet = answersOnTailnet
        self.tailnetListeners = tailnetListeners
        self.route = route
        self.tailnetName = tailnetName
    }

    /// A route this devsite cannot read leaves the rest, so `doctor` still names the node's version and pid.
    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(String.self, forKey: .version)
        pid = try fields.decode(Int.self, forKey: .pid)
        projects = try fields.decode([String: Project].self, forKey: .projects)
        runtime = try fields.decodeIfPresent(String.self, forKey: .runtime)
        answersOnTailnet = try fields.decodeIfPresent(Bool.self, forKey: .answersOnTailnet)
        tailnetListeners = try fields.decodeIfPresent([TailnetListener].self, forKey: .tailnetListeners)
        route = try? fields.decodeIfPresent(RouteState.self, forKey: .route)
        tailnetName = try fields.decodeIfPresent(String.self, forKey: .tailnetName)
    }
}

/// A project as a client gets it. The node stores it as a type of its own, so a stored field reaches a client only once this type names it.
package struct Project: Codable, Equatable, Sendable {
    /// The package.json name of the project, for the offline page.
    package let project: String
    package let port: Int
    package let folder: String
    package let machine: String
    /// Whether the project's dev server answers on this machine.
    package let live: Bool
    /// The moment of the last start, in UTC (`2026-01-31T09:00:00Z`); a day (`2026-01-31`) from an older node.
    package let lastUsed: String
    package let devsiteVersion: String
    /// nil when the node could not find it, and from an older node.
    package let startCommand: StartCommand?

    /// devsite 2.0's node, which a machine can still run, names the machine `mac`.
    private enum OlderKeys: String, CodingKey {
        case mac
    }

    package init(
        project: String, port: Int, folder: String, machine: String, live: Bool, lastUsed: String,
        devsiteVersion: String, startCommand: StartCommand?,
    ) {
        self.project = project
        self.port = port
        self.folder = folder
        self.machine = machine
        self.live = live
        self.lastUsed = lastUsed
        self.devsiteVersion = devsiteVersion
        self.startCommand = startCommand
    }

    /// A field an older node left out reads as empty, and a start command this devsite cannot read as none.
    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let older = try decoder.container(keyedBy: OlderKeys.self)
        project = try fields.decodeIfPresent(String.self, forKey: .project) ?? ""
        port = try fields.decode(Int.self, forKey: .port)
        folder = try fields.decode(String.self, forKey: .folder)
        machine = try fields.decodeIfPresent(String.self, forKey: .machine)
            ?? older.decodeIfPresent(String.self, forKey: .mac) ?? ""
        live = try fields.decodeIfPresent(Bool.self, forKey: .live) ?? false
        lastUsed = try fields.decodeIfPresent(String.self, forKey: .lastUsed) ?? ""
        devsiteVersion = try fields.decodeIfPresent(String.self, forKey: .devsiteVersion) ?? ""
        startCommand = try? fields.decodeIfPresent(StartCommand.self, forKey: .startCommand)
    }
}

/// The line that last started a project's dev server, in the directory it ran in.
package struct StartCommand: Codable, Equatable, Sendable {
    package let cwd: String
    package let command: String

    package init(cwd: String, command: String) {
        self.cwd = cwd
        self.command = command
    }
}

/// One per Tailscale IP of this machine: the address the node listens on for other machines, with the error code while another program holds the port, and the fallback address it listens on meanwhile.
package struct TailnetListener: Codable, Equatable, Sendable {
    package let address: String
    package let error: String?
    package let fallback: String?

    package init(address: String, error: String?, fallback: String?) {
        self.address = address
        self.error = error
        self.fallback = fallback
    }
}
