/// One machine of `GET /peers`: what this machine's node got from the other machine's node (#126).
package struct PeerState: Codable, Equatable, Sendable {
    package enum State: Equatable, Sendable {
        case sameProtocol
        case denied
        case refused
        case timeout
        /// No answer from the node of a machine that is up.
        case blocked
        /// programOnUpMachine: the other program gave an HTTP answer, on a machine that answers `tailscale ping` (#171).
        case notANode(programOnUpMachine: Bool)
        /// The number the node named, nil when it is no number.
        case otherProtocol(Int?)
    }

    package let machine: String
    /// nil from an older node, as is the port.
    package let ip: String?
    /// The port the call went to.
    package let port: Int?
    package let state: State

    private enum Keys: String, CodingKey {
        case machine, ip, port, state, programOnUpMachine
        case otherProtocol = "protocol"
        /// devsite 2.0's node, which a machine can still run, names the machine `mac`.
        case mac
    }

    private enum StateName: String {
        case sameProtocol = "same-protocol"
        case denied
        case refused
        case timeout
        case blocked
        case notANode = "not-a-node"
        case otherProtocol = "other-protocol"
    }

    package init(machine: String, ip: String, port: Int, state: State) {
        self.machine = machine
        self.ip = ip
        self.port = port
        self.state = state
    }

    /// A state this client does not know reads as otherProtocol: a node on another protocol may name states this one lacks.
    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        machine = try fields.decodeIfPresent(String.self, forKey: .machine) ?? fields.decode(String.self, forKey: .mac)
        ip = try fields.decodeIfPresent(String.self, forKey: .ip)
        port = try fields.decodeIfPresent(Int.self, forKey: .port)
        state = switch try StateName(rawValue: fields.decode(String.self, forKey: .state)) {
        case .sameProtocol: .sameProtocol
        case .denied: .denied
        case .refused: .refused
        case .timeout: .timeout
        case .blocked: .blocked
        case .notANode:
            try .notANode(
                programOnUpMachine: fields.decodeIfPresent(Bool.self, forKey: .programOnUpMachine) ?? false,
            )
        case .otherProtocol, nil: .otherProtocol(try? fields.decodeIfPresent(Int.self, forKey: .otherProtocol))
        }
    }

    package func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(machine, forKey: .machine)
        try fields.encodeIfPresent(ip, forKey: .ip)
        try fields.encodeIfPresent(port, forKey: .port)
        let name: StateName = switch state {
        case .sameProtocol: .sameProtocol
        case .denied: .denied
        case .refused: .refused
        case .timeout: .timeout
        case .blocked: .blocked
        case .notANode: .notANode
        case .otherProtocol: .otherProtocol
        }
        try fields.encode(name.rawValue, forKey: .state)
        if case let .otherProtocol(number) = state {
            try fields.encode(number, forKey: .otherProtocol)
        }
        if case .notANode(programOnUpMachine: true) = state {
            try fields.encode(true, forKey: .programOnUpMachine)
        }
    }
}
