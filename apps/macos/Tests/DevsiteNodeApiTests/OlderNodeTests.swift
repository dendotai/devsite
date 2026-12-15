// The answers of a node on an older or a newer devsite, which another machine can still run.
import DevsiteNodeApi
import Foundation
import Testing

private func read<Answer: Decodable>(_: Answer.Type, _ json: String) throws -> Answer {
    try JSONDecoder().decode(Answer.self, from: Data(json.utf8))
}

@Test func `a status of an older node reads, with the fields it leaves out as absent`() throws {
    let status = try read(Status.self, """
    {"version":"2.0.0","pid":7,"projects":{"web":{"port":52011,"folder":"/Users/me/web","mac":"Mac mini"}}}
    """)
    #expect(status.projects["web"] == Project(
        project: "", port: 52011, folder: "/Users/me/web", machine: "Mac mini", live: false, lastUsed: "",
        devsiteVersion: "", startCommand: nil,
    ))
    #expect(status.runtime == nil)
    #expect(status.answersOnTailnet == nil)
    #expect(status.tailnetListeners == nil)
    #expect(status.route == nil)
    #expect(status.tailnetName == nil)
}

@Test func `a machine under its older name reads, with no ip and port`() throws {
    let peer = try read(PeerState.self, #"{"mac":"Mac mini","state":"same-protocol"}"#)
    #expect(peer.machine == "Mac mini")
    #expect(peer.ip == nil)
    #expect(peer.port == nil)
    #expect(peer.state == .sameProtocol)
}

@Test func `a peer state this devsite does not know reads as another protocol`() throws {
    let peer = try read(PeerState.self, #"{"machine":"Mac mini","state":"a-state-from-later","protocol":2}"#)
    #expect(peer.state == .otherProtocol(2))
}

@Test func `a route role this devsite does not know reads as unknown`() throws {
    let route = try read(RouteState.self, #"{"role":"a-role-from-later"}"#)
    #expect(route == .unknown(why: "the role a-role-from-later is not one this devsite knows"))
}

@Test func `another node's project reads without the fields an older node leaves out`() throws {
    let answer = try read(PeerProjectAnswer.self, #"{"project":{"folder":"~/web","live":true}}"#)
    #expect(answer.project?.live == true)
    #expect(answer.project?.startLine == nil)
}

@Test func `a name the node does not know is sent as null`() throws {
    let sent = try JSONEncoder().encode(PeerProjectAnswer(project: nil))
    #expect(String(bytes: sent, encoding: .utf8) == #"{"project":null}"#)
}

@Test func `a status of a devsite 2.0 node that follows the main machine reads, with that machine under its older name`(
) throws {
    let status = try read(Status.self, """
    {"version":"2.0.0","pid":7,"projects":{},"route":{"role":"follower","mac":"Mac mini","ip":"100.64.0.2"}}
    """)
    #expect(status.route == .follower(machine: "Mac mini", ip: "100.64.0.2"))
}

@Test(arguments: [
    #""projects":{},"route":{"role":"unknown"}"#,
    #""projects":{"web":{"port":52011,"folder":"/Users/me/web","startCommand":{"command":"bun dev"}}}"#,
])
func `a route or a start command this devsite cannot read leaves the rest of the status`(fields: String) throws {
    let status = try read(Status.self, #"{"version":"9.0.0","pid":7,\#(fields)}"#)
    #expect(status.version == "9.0.0")
    #expect(status.route == nil)
    #expect(status.projects["web"]?.startCommand == nil)
}
