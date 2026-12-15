// The answers a node gives the node on another machine, at its Tailscale IP.

/// `GET /hello`. routeWriter: whether this node can write the split DNS route.
package struct Hello: Codable, Sendable {
    package let routeWriter: Bool

    package init(routeWriter: Bool) {
        self.routeWriter = routeWriter
    }
}

/// `GET /projects/<name>`; `project` is null for a name the node does not know.
package struct PeerProjectAnswer: Codable, Sendable {
    package let project: PeerProject?

    package init(project: PeerProject?) {
        self.project = project
    }

    package func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(project, forKey: .project)
    }
}

/// What a node tells another node about one of its projects; folder, and the folder in startLine, start with `~` for a path in its home. project, lastUsed and startLine are absent from an older node.
package struct PeerProject: Codable, Sendable {
    package let folder: String
    package let live: Bool
    package let project: String?
    package let lastUsed: String?
    package let startLine: String?

    package init(folder: String, live: Bool, project: String?, lastUsed: String?, startLine: String?) {
        self.folder = folder
        self.live = live
        self.project = project
        self.lastUsed = lastUsed
        self.startLine = startLine
    }
}
