// The devsite node's API as `doctor` reads it: `GET /status` and `GET /peers`, in the shapes apps/macos/Sources/DevsiteNode/Api.swift writes. Fields an older node leaves out are optional.
import DevsiteMachine
import DevsiteNode
import Foundation

struct NodeStatus: Decodable {
    let version: String
    let pid: Int
    let projects: [String: NodeProject]
    let tailnetListeners: [TailnetListenerState]?
    /// The program the node runs on, and whether a call from this machine to the node on its Tailscale IP gets the node's answer: the macOS firewall check reads both.
    let runtime: String?
    let answersOnTailnet: Bool?
    /// The name Tailscale gives this machine, which the other machines list it by.
    let tailnetName: String?
}

struct NodeProject: Decodable {
    let folder: String
    let devsiteVersion: String
    /// Whether the project's dev server answers on this machine; absent from an older node.
    let live: Bool?
}

/// One per Tailscale IP of this machine: the address the node listens on for other machines, with the error code while another program holds the port, and the fallback address it listens on meanwhile.
struct TailnetListenerState: Decodable {
    let address: String
    let error: String?
    let fallback: String?
}

/// What the node's call to another machine's node got (#126, #171); ip and port are absent from an older node.
struct PeerStatus: Decodable {
    /// A state this client does not know reads as other-protocol: a node on another protocol may name states this one lacks.
    enum State: String, Decodable {
        case sameProtocol = "same-protocol"
        case denied
        case refused
        case timeout
        case blocked
        case notANode = "not-a-node"
        case otherProtocol = "other-protocol"

        init(from decoder: Decoder) throws {
            self = try State(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .otherProtocol
        }
    }

    let machine: String
    let ip: String?
    let port: Int?
    let state: State
    let otherProtocol: Int?
    let programOnUpMachine: Bool?

    private enum CodingKeys: String, CodingKey {
        case machine, ip, port, state, programOnUpMachine
        case otherProtocol = "protocol"
        /// devsite 2.0's node, which a machine can still run, names the machine `mac`.
        case mac
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        machine = try fields.decodeIfPresent(String.self, forKey: .machine) ?? fields.decode(String.self, forKey: .mac)
        ip = try fields.decodeIfPresent(String.self, forKey: .ip)
        port = try fields.decodeIfPresent(Int.self, forKey: .port)
        state = try fields.decode(State.self, forKey: .state)
        otherProtocol = try? fields.decodeIfPresent(Int.self, forKey: .otherProtocol)
        programOnUpMachine = try fields.decodeIfPresent(Bool.self, forKey: .programOnUpMachine)
    }
}

/// One array entry, nil when it does not decode, so one entry the client cannot read drops only itself.
private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

enum NodeAnswer {
    case answered(NodeStatus)
    case failed(why: String)

    var isAnswered: Bool {
        if case .answered = self {
            return true
        }
        return false
    }
}

let nodeAddress = "127.0.0.1:\(nodePort)"

extension Context {
    /// DEVSITE_NODE points the client at a test's node.
    var nodeUrl: String {
        env.devsite.node ?? "http://\(nodeAddress)"
    }

    func readNode() async -> NodeAnswer {
        guard let answer = await httpGet("\(nodeUrl)/status", seconds: 2) else { return .failed(why: "no answer") }
        guard answer.succeeded else { return .failed(why: "HTTP \(answer.status)") }
        guard let status = try? JSONDecoder().decode(NodeStatus.self, from: answer.body) else {
            return .failed(why: "no answer")
        }
        return .answered(status)
    }

    /// The node's answer can take 3 s for `tailscale status` plus 1.5 s for a machine that does not reply, so the wait is longer than both.
    func readPeers() async -> [PeerStatus] {
        guard let answer = await httpGet("\(nodeUrl)/peers", seconds: 6), answer.succeeded else { return [] }
        let entries = (try? JSONDecoder().decode([Lossy<PeerStatus>].self, from: answer.body)) ?? []
        return entries.compactMap(\.value)
    }

    /// The node's executable is the app's when both paths lead to one file; a test's app links to the program its stand-in node names.
    func runsFromApp(_ runtime: String?) -> Bool {
        guard let runtime, let node = realpath(runtime) else { return false }
        return node == realpath(appNode)
    }

    /// devsite's Team ID; an app that this team did not sign never counts as devsite's.
    func signedByDevsite(_ app: String) -> Bool {
        let requirement = "=anchor apple generic and certificate leaf[subject.OU] = \"HYZ7NPA77G\""
        return exec("codesign", ["--verify", "--deep", "--strict", "-R\(requirement)", app], seconds: TimeLimit.slow)
            .status == 0
    }
}

/// The port of an address `host:port`.
func portOf(_ address: String) -> Int {
    Int(address.split(separator: ":").last ?? "") ?? 0
}
