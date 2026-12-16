// Where a name is live (#294): here, on another machine, or nowhere, and why. Every request, tunnel, start, and certificate ask takes the answer from here.
import DevsiteMachine
import DevsiteNodeApi
import DevsitePeers
import DevsiteProjects
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// A live name found on another machine is kept this long, so a page's many requests do not each ask every machine; a name live on no machine is asked again at the next request, so a dev server started on any machine opens at once.
private let livePeerSeconds = 5.0

enum Place: Sendable {
    case here(port: Int)
    case elsewhere(Peer)
    /// records: what each other machine that was asked knows of the name; why: for each of them, why it is not live there, for the log line of the offline page.
    case nowhere(records: [PeerRecord], why: [String])
}

enum StartAnswer: Sendable {
    /// The name is live on another machine: the start is refused with this text.
    case elsewhere(String)
    case started(Started)
}

final class LiveNames: Sendable {
    private struct State {
        /// The machine where each name was last found live.
        var kept: [String: (peer: Peer, until: Date)] = [:]
        /// The question to the other machines in flight for each name, which every request for the name waits on.
        var asking: [String: Task<Place, Never>] = [:]
        /// The names whose offline page went to the log since each was last live, as an open page of a stopped dev server asks again every second.
        var loggedOffline: Set<String> = []
    }

    let projects: Projects
    let tailnet: TailnetReader
    private let caller: PeerCaller
    private let clock: any NodeClock
    private let state = NIOLockedValueBox(State())

    init(projects: Projects, tailnet: TailnetReader, caller: PeerCaller, clock: any NodeClock) {
        self.projects = projects
        self.tailnet = tailnet
        self.caller = caller
        self.clock = clock
    }

    /// Where a request for the name goes. Complete at once when the node knows it. The peer list is the last refresh's, as this runs for each request of a page; the requests of a page's burst share one question, as hundreds of calls at once fail (#267).
    /// relayed: another node sent the request, so it is served from this machine's projects only.
    func find(_ name: String, relayed: Bool, on loop: any EventLoop) -> EventLoopFuture<Place> {
        if let port = projects.livePort(name) {
            return loop.makeSucceededFuture(.here(port: port))
        }
        if relayed {
            return loop.makeSucceededFuture(.nowhere(records: [], why: []))
        }
        if let kept = state.withLockedValue({ $0.kept[name] }), kept.until > clock.now {
            return loop.makeSucceededFuture(.elsewhere(kept.peer))
        }
        let question = state.withLockedValue { state in
            if let asking = state.asking[name] {
                return asking
            }
            let asking = Task { await self.askOnce(name) }
            state.asking[name] = asking
            return asking
        }
        let promise = loop.makePromise(of: Place.self)
        promise.completeWithTask { await question.value }
        return promise.futureResult
    }

    private func askOnce(_ name: String) async -> Place {
        let found = await caller.records(of: name, on: tailnet.last?.peers ?? [])
        // The answer is kept before the question ends, so no request comes between to ask again.
        state.withLockedValue { state in
            if let live = found.live {
                state.kept[name] = (live.peer, clock.now.addingTimeInterval(livePeerSeconds))
                state.loggedOffline.remove(name)
            }
            state.asking[name] = nil
        }
        return found.live.map { .elsewhere($0.peer) } ?? .nowhere(records: found.all, why: found.why)
    }

    /// An answer came from the dev server on that machine. A page that loads for longer than livePeerSeconds then asks no question in the middle of its burst, when that machine's node can be too busy to answer in time (#269).
    func keepLive(_ name: String, on peer: Peer) {
        state.withLockedValue { $0.kept[name] = (peer, clock.now.addingTimeInterval(livePeerSeconds)) }
    }

    /// The machine where the name was live gave no answer: the next request asks again.
    func forgetLive(_ name: String) {
        state.withLockedValue { $0.kept[name] = nil }
    }

    /// The dev server here did not answer a request: whether the name is still live here.
    func stillLive(_ name: String, port: Int) -> EventLoopFuture<Bool> {
        projects.stillListens(name, port: port)
    }

    /// Gives the name to a dev server on this machine, unless it is live on another one. The name alone decides, so two repos with one devSite name meet the same refusal as one repo on two machines.
    func start(_ name: String, _ devServer: DevServerStart) async throws -> StartAnswer {
        if let fresh = await tailnet.read(), let live = await caller.records(of: name, on: fresh.peers).live {
            return .elsewhere("\(name).internal runs on \(live.peer.machine) from \(live.project.folder)")
        }
        let started = try await projects.start(name, devServer).get()
        state.withLockedValue { _ = $0.loggedOffline.remove(name) }
        return .started(started)
    }

    /// Whether this machine or another one knows the name, live or not.
    func isKnown(_ name: String) async -> Bool {
        if projects[name] != nil {
            return true
        }
        return await !caller.records(of: name, on: tailnet.last?.peers ?? []).all.isEmpty
    }

    /// Marks the name as offline in the log; the answer is whether this offline page is the first since the name was last live. A name that went live here while its question waited gets no mark, so its next offline page is logged.
    func markOffline(_ name: String) -> Bool {
        projects.livePort(name) == nil && state.withLockedValue { $0.loggedOffline.insert(name).inserted }
    }
}
