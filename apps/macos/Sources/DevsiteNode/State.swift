// The node's state.json, at the path devsite's TypeScript node wrote, so a machine that ran that node keeps its projects; a file from before the `mac` key became `machine` reads each machine name as empty.
import Foundation

struct Project: Codable, Equatable {
    /// The package.json name of the project, for the offline page.
    var project: String
    var port: Int
    var folder: String
    var machine: String
    var live: Bool
    /// The moment of the last start, in UTC (`2026-01-31T09:00:00Z`); a day (`2026-01-31`) from an older devsite. Both sort as text.
    var lastUsed: String
    var devsiteVersion: String
    /// Absent when the node could not find it, and from an older devsite.
    var startCommand: StartCommand?
    /// The dev server's process; absent when an older devsite started it, and then only its port tells whether it runs.
    var process: DevServerProcess?

    init(
        project: String, port: Int, folder: String, machine: String, live: Bool, lastUsed: String,
        devsiteVersion: String,
        startCommand: StartCommand?, process: DevServerProcess?,
    ) {
        self.project = project
        self.port = port
        self.folder = folder
        self.machine = machine
        self.live = live
        self.lastUsed = lastUsed
        self.devsiteVersion = devsiteVersion
        self.startCommand = startCommand
        self.process = process
    }

    /// A field an older node left out reads as empty.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        project = try fields.decodeIfPresent(String.self, forKey: .project) ?? ""
        port = try fields.decode(Int.self, forKey: .port)
        folder = try fields.decode(String.self, forKey: .folder)
        machine = try fields.decodeIfPresent(String.self, forKey: .machine) ?? ""
        live = try fields.decodeIfPresent(Bool.self, forKey: .live) ?? false
        lastUsed = try fields.decodeIfPresent(String.self, forKey: .lastUsed) ?? ""
        devsiteVersion = try fields.decodeIfPresent(String.self, forKey: .devsiteVersion) ?? ""
        startCommand = try? fields.decodeIfPresent(StartCommand.self, forKey: .startCommand)
        process = try? fields.decodeIfPresent(DevServerProcess.self, forKey: .process)
    }
}

/// An entry the node cannot read is left out, so one bad project keeps the others.
private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

/// earlier: the dev servers of a name that still run behind a newer one, oldest first. fallbackPort: the port the OS last gave this node's listener for other machines, which it asks for again first. peerPorts: the port each other machine's node told, by that machine's Tailscale IP.
struct NodeState: Codable {
    var projects: [String: Project] = [:]
    var earlier: [String: [Project]] = [:]
    var fallbackPort: Int?
    var peerPorts: [String: Int] = [:]

    init() {}

    /// Each part is optional, as in a file an earlier node wrote; a port that is not a port is dropped.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        projects = try fields.decodeIfPresent([String: Lenient<Project>].self, forKey: .projects)?
            .compactMapValues(\.value) ?? [:]
        earlier = ((try? fields.decodeIfPresent([String: [Lenient<Project>]].self, forKey: .earlier)) ?? nil)?
            .mapValues { $0.compactMap(\.value) }.filter { projects[$0.key] != nil && !$0.value.isEmpty } ?? [:]
        fallbackPort = (try? fields.decodeIfPresent(Int.self, forKey: .fallbackPort)).flatMap(\.self)
            .flatMap { isPort($0) ? $0 : nil }
        peerPorts = ((try? fields.decodeIfPresent([String: Int].self, forKey: .peerPorts)) ?? nil)?
            .filter { isPort($0.value) } ?? [:]
    }
}

func isPort(_ number: Int) -> Bool {
    (1 ... 65535).contains(number)
}

/// DEVSITE_USER_HOME points every path at a scratch home in tests.
public func userHome(_ env: [String: String]) -> String {
    if let home = env["DEVSITE_USER_HOME"], !home.isEmpty {
        return home
    }
    return FileManager.default.homeDirectoryForCurrentUser.path
}

/// The log the node writes itself when the app's agent starts it with `--log`.
public func nodeLogFile(_ env: [String: String]) -> String {
    "\(userHome(env))/Library/Logs/devsite/node.log"
}

/// devsite's directory in the user's Application Support: the node's state, the settings, and the update's marker.
public func supportDir(_ env: [String: String]) -> String {
    "\(userHome(env))/Library/Application Support/devsite"
}

func stateFile(_ env: [String: String]) -> String {
    "\(supportDir(env))/state.json"
}

/// Appends to the file, and creates it and its directory when missing.
public func appendText(_ text: String, to file: String) {
    if let handle = FileHandle(forWritingAtPath: file) {
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try? handle.close()
    } else {
        try? FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
        )
        FileManager.default.createFile(atPath: file, contents: Data(text.utf8))
    }
}

func readState(_ file: String) -> NodeState {
    do {
        return try JSONDecoder().decode(NodeState.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return NodeState()
    } catch {
        logError("\(file) is unreadable (\(error.localizedDescription)); starting empty")
        return NodeState()
    }
}

/// Write-then-rename: a reader, or a kill mid-write, never sees a truncated file.
func writeState(_ file: String, _ state: NodeState) throws {
    let url = URL(fileURLWithPath: file)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(state)
    data.append(0x0A)
    let tmp = URL(fileURLWithPath: "\(file).\(getpid()).tmp")
    try data.write(to: tmp)
    guard rename(tmp.path, file) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// A moment as `lastUsed` holds it: UTC, to the second.
func moment(_ date: Date) -> String {
    date.ISO8601Format()
}

let unusedDays = 90

/// An unused project leaves the state, so its name leaves the offline page and Caddy's certificate ask; its next start writes the entry again. lastUsed changes only at a start, so a live project stays whatever its date.
func removeUnused(_ state: inout NodeState) -> Bool {
    let cutoff = moment(Date().addingTimeInterval(-Double(unusedDays) * 86400))
    let before = state.projects.count
    state.projects = state.projects.filter { $0.value.live || $0.value.lastUsed > cutoff }
    return state.projects.count != before
}

/// A line in the node's log, which the agent's `--log` sends to ~/Library/Logs/devsite/node.log.
public func logError(_ message: String) {
    FileHandle.standardError.write(Data("devsite node: \(message)\n".utf8))
}
