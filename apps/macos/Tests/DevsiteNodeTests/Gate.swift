// A call to something outside the node, which a test can hold open.
import NIOConcurrencyHelpers

final class Gate: Sendable {
    private struct State {
        var holds = false
        var held: [CheckedContinuation<Void, Never>] = []
    }

    private let state = NIOLockedValueBox(State())

    /// A call waits here.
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

    func pass() async {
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
}
