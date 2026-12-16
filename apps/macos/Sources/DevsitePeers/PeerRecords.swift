// The question for one name to the nodes on the other machines (#66): the record each one has of it.
import DevsiteNodeApi
import NIOConcurrencyHelpers

package struct PeerRecord: Sendable {
    package let peer: Peer
    package let project: PeerProject
}

/// What a question for a name found on the other machines. live: the record of the machine where the name is live; why: for each other machine with no live record, why not, for the log line of an offline page.
package struct PeerRecords: Sendable {
    package internal(set) var live: PeerRecord?
    package internal(set) var all: [PeerRecord] = []
    package internal(set) var why: [String] = []
}

private extension PeerAnswer {
    /// Why a machine's answer holds no record of the name, after the machine's name in a log line.
    func missed(_ name: String) -> String {
        switch self {
        case .answer: "does not know \(name)"
        case .otherProtocol: "runs another version of devsite"
        case .notANode: "has no devsite node at its port"
        case .refused: "refused the call"
        case .timeout: "did not answer in time"
        case .denied: "refused this machine's call"
        }
    }
}

extension PeerCaller {
    /// One machine's record of a name, or why it has none.
    private func record(of name: String, on peer: Peer) async -> (record: PeerRecord?, why: String?) {
        var answer = await ask(peer, "/projects/\(name)")
        // A call refused or dropped at once, as in a page's burst, is asked once more, all its ports again; a machine that sleeps times out, and is not.
        switch answer {
        case .refused, .notANode(http: false):
            answer = await ask(peer, "/projects/\(name)")
        default:
            break
        }
        guard let project = answer.read(PeerProjectAnswer.self)?.project
        else { return (nil, "\(peer.machine) \(answer.missed(name))") }
        let record = PeerRecord(peer: peer, project: project)
        return (record, project.live ? nil : "\(peer.machine) does not have \(name) live")
    }

    /// Each machine's record of a name, until one says it is live: the relay needs no more, and a machine that sleeps costs no wait then.
    package func records(of name: String, on peers: [Peer]) async -> PeerRecords {
        guard !peers.isEmpty else { return PeerRecords(why: ["this machine knows no other machine"]) }
        return await withCheckedContinuation { continuation in
            let tally = NIOLockedValueBox((left: peers.count, found: PeerRecords(), done: false))
            for peer in peers {
                Task {
                    let (record, why) = await self.record(of: name, on: peer)
                    let result: PeerRecords? = tally.withLockedValue { tally in
                        if let record {
                            tally.found.all.append(record)
                        }
                        if let why {
                            tally.found.why.append(why)
                        }
                        tally.left -= 1
                        guard !tally.done else { return nil }
                        if let record, record.project.live {
                            tally.done = true
                            tally.found.live = record
                            return tally.found
                        }
                        guard tally.left == 0 else { return nil }
                        tally.done = true
                        return tally.found
                    }
                    if let result {
                        continuation.resume(returning: result)
                    }
                }
            }
        }
    }
}
