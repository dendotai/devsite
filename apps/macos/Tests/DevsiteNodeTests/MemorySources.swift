// What a node takes from Tailscale's API and from macOS, in memory: the split DNS route, and the sleep and the wake.
import DevsiteMainMachine
import DevsiteNode
import Foundation
import NIOConcurrencyHelpers

let secretOfTailnet = "tskey-client-k123CNTRL-abc456"

/// The `internal` split DNS route as Tailscale keeps it, and every write to it.
final class MemorySplitDns: Sendable {
    struct Write: Sendable {
        let ip: String
        let moment: Date
    }

    private struct State {
        var route: [String]
        var writes: [Write] = []
        var reads = 0
        var down = false
        var holds = false
        var held: [CheckedContinuation<Void, Never>] = []
    }

    private let state: NIOLockedValueBox<State>
    private let clock: MemoryClock

    init(route: [String], clock: MemoryClock) {
        state = NIOLockedValueBox(State(route: route))
        self.clock = clock
    }

    var route: [String] {
        get { state.withLockedValue { $0.route } }
        set { state.withLockedValue { $0.route = newValue } }
    }

    var writes: [Write] {
        state.withLockedValue { $0.writes }
    }

    /// The reads Tailscale's API answered.
    var reads: Int {
        state.withLockedValue { $0.reads }
    }

    /// Tailscale's API gives no answer.
    func setDown(_ down: Bool) {
        state.withLockedValue { $0.down = down }
    }

    /// A call waits in Tailscale's API.
    var isHolding: Bool {
        state.withLockedValue { !$0.held.isEmpty }
    }

    /// Every later call waits for `release`.
    func hold() {
        state.withLockedValue { $0.holds = true }
    }

    func release() {
        let held = state.withLockedValue { state in
            state.holds = false
            defer { state.held = [] }
            return state.held
        }
        for call in held {
            call.resume()
        }
    }

    private func arrive() async {
        await withCheckedContinuation { call in
            let waits = state.withLockedValue { state in
                if state.holds {
                    state.held.append(call)
                }
                return state.holds
            }
            if !waits {
                call.resume()
            }
        }
    }

    fileprivate func read() async -> [String]? {
        await arrive()
        return state.withLockedValue { state in
            guard !state.down else { return nil }
            state.reads += 1
            return state.route
        }
    }

    fileprivate func write(_ ip: String) async -> Bool {
        await arrive()
        return state.withLockedValue { state in
            guard !state.down else { return false }
            state.route = [ip]
            state.writes.append(Write(ip: ip, moment: clock.now))
            return true
        }
    }
}

/// The route as a node with one secret reaches it; Tailscale refuses every other secret.
struct RouteWithSecret: SplitDnsRoute {
    let secret: String
    let dns: MemorySplitDns

    func read() async -> [String]? {
        secret == secretOfTailnet ? await dns.read() : nil
    }

    func write(_ ip: String) async -> Bool {
        secret == secretOfTailnet ? await dns.write(ip) : false
    }
}

/// The sleep and the wake of one machine, as macOS tells its node.
final class MemorySleepEvents: SleepEvents {
    private struct Handlers {
        var sleep: @Sendable () async -> Void
        var wake: @Sendable () async -> Void
    }

    private let handlers = NIOLockedValueBox<Handlers?>(nil)

    func start(sleep: @escaping @Sendable () async -> Void, wake: @escaping @Sendable () async -> Void) {
        handlers.withLockedValue { $0 = Handlers(sleep: sleep, wake: wake) }
    }

    func stop() {
        handlers.withLockedValue { $0 = nil }
    }

    /// Returns once the node lets the machine sleep.
    func sleep() async {
        await handlers.withLockedValue { $0 }?.sleep()
    }

    func wake() async {
        await handlers.withLockedValue { $0 }?.wake()
    }
}
