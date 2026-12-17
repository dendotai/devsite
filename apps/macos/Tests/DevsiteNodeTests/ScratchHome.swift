// The home of one node in a test. A node that starts again on the same home finds the files of the one before it.
import Foundation
import Testing

final class ScratchHome: Sendable {
    let path = FileManager.default.temporaryDirectory.appending(path: "devsite-machine-\(UUID().uuidString)").path

    init() {}

    /// With a state file that holds the ports other machines' nodes told an earlier node.
    init(peerPorts: [String: Int]) throws {
        let file = URL(fileURLWithPath: stateFile)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["projects": [String: String](), "peerPorts": peerPorts])
            .write(to: file)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }

    private var stateFile: String {
        "\(path)/Library/Application Support/devsite/state.json"
    }

    /// The state file; empty before the node writes one.
    func state() throws -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: stateFile) else { return [:] }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    func savedProjects() throws -> [String: [String: Any]] {
        try state()["projects"] as? [String: [String: Any]] ?? [:]
    }

    /// The port the OS gave this node while every port it tries first was taken.
    func fallbackPort() throws -> Int {
        try #require(state()["fallbackPort"] as? Int)
    }

    func peerPorts() throws -> [String: Int] {
        try state()["peerPorts"] as? [String: Int] ?? [:]
    }
}
