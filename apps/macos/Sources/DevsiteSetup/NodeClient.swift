// The devsite node's API as `doctor` reads it: `GET /status` and `GET /peers`.
import DevsiteCaddy
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps
import Foundation

/// One array entry, nil when it does not decode, so one entry the client cannot read drops only itself.
private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

enum NodeAnswer {
    case answered(Status)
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
    var nodeUrl: String {
        env.devsite.node ?? "http://\(nodeAddress)"
    }

    func readNode() async -> NodeAnswer {
        guard let answer = await httpGet("\(nodeUrl)/status", seconds: 2) else { return .failed(why: "no answer") }
        guard answer.succeeded else { return .failed(why: "HTTP \(answer.status)") }
        guard let status = try? JSONDecoder().decode(Status.self, from: answer.body) else {
            return .failed(why: "no answer")
        }
        return .answered(status)
    }

    /// The node's answer can take 3 s for `tailscale status` plus 1.5 s for a machine that does not reply, so the wait is longer than both.
    func readPeers() async -> [PeerState] {
        guard let answer = await httpGet("\(nodeUrl)/peers", seconds: 6), answer.succeeded else { return [] }
        let entries = (try? JSONDecoder().decode([Lossy<PeerState>].self, from: answer.body)) ?? []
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

/// The name Caddy's certificate checks open: a project the node knows.
func certTarget(_ node: NodeAnswer) -> CertTarget {
    guard case let .answered(status) = node else { return .skip("the devsite node does not answer") }
    guard let name = status.projects.keys.sorted().first else { return .skip("no project has run on this machine yet") }
    return .host("\(name).internal")
}
