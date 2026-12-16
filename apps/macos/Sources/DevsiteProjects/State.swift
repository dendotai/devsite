// The node's state.json, at the path devsite's TypeScript node wrote, so a machine that ran that node keeps its projects; a file from before the `mac` key became `machine` reads each machine name as empty.
import DevsiteMachine
import DevsiteNodeApi
import Foundation

/// A project as state.json holds it. A client gets `answer`, so a field added here reaches none.
struct StoredProject: Codable, Equatable {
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

    var answer: Project {
        Project(
            project: project, port: port, folder: folder, machine: machine, live: live, lastUsed: lastUsed,
            devsiteVersion: devsiteVersion, startCommand: startCommand,
        )
    }
}

/// An entry the node cannot read is left out, so one bad project keeps the others.
private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

/// The ports the state file keeps for the calls between machines. fallback: the port the OS last gave this node's listener for other machines, which it asks for again first. peers: the port each other machine's node told, by that machine's Tailscale IP.
package struct SavedPorts: Equatable, Sendable {
    package var fallback: Int?
    package var peers: [String: Int]
}

/// The whole file. earlier: the dev servers of a name that still run behind a newer one, oldest first.
struct SavedState: Codable, Equatable {
    var projects: [String: StoredProject] = [:]
    var earlier: [String: [StoredProject]] = [:]
    var fallbackPort: Int?
    var peerPorts: [String: Int] = [:]

    init() {}

    var ports: SavedPorts {
        get { SavedPorts(fallback: fallbackPort, peers: peerPorts) }
        set { (fallbackPort, peerPorts) = (newValue.fallback, newValue.peers) }
    }

    /// Each part is optional, as in a file an earlier node wrote; a port that is not a port is dropped.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        projects = try fields.decodeIfPresent([String: Lenient<StoredProject>].self, forKey: .projects)?
            .compactMapValues(\.value) ?? [:]
        earlier = ((try? fields.decodeIfPresent([String: [Lenient<StoredProject>]].self, forKey: .earlier)) ?? nil)?
            .mapValues { $0.compactMap(\.value) }.filter { projects[$0.key] != nil && !$0.value.isEmpty } ?? [:]
        fallbackPort = (try? fields.decodeIfPresent(Int.self, forKey: .fallbackPort)).flatMap(\.self)
            .flatMap { isPort($0) ? $0 : nil }
        peerPorts = ((try? fields.decodeIfPresent([String: Int].self, forKey: .peerPorts)) ?? nil)?
            .filter { isPort($0.value) } ?? [:]
    }
}

func stateFile(_ env: [String: String]) -> String {
    "\(supportDir(env))/state.json"
}

func readState(_ file: String) -> SavedState {
    do {
        return try JSONDecoder().decode(SavedState.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return SavedState()
    } catch {
        logError("\(file) is unreadable (\(error.localizedDescription)); starting empty")
        return SavedState()
    }
}

/// Write-then-rename: a reader, or a kill mid-write, never sees a truncated file.
func writeState(_ file: String, _ state: SavedState) throws {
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

private let unusedDays = 90

extension SavedState {
    /// An unused project leaves the state, so its name leaves the offline page and Caddy's certificate ask; its next start writes the entry again. lastUsed changes only at a start, so a live project stays whatever its date.
    mutating func removeUnused() {
        let cutoff = moment(Date().addingTimeInterval(-Double(unusedDays) * 86400))
        projects = projects.filter { $0.value.live || $0.value.lastUsed > cutoff }
    }
}
