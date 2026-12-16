// The time of every machine in a test, which only the test moves.
import DevsiteMachine
import Foundation
import NIOConcurrencyHelpers

final class MemoryClock: Sendable {
    private struct Sleeper {
        let machine: String
        let until: Date
        let seconds: Double
        let repeats: Bool
        let wake: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Date(timeIntervalSinceReferenceDate: 0)
        var sleepers: [UUID: Sleeper] = [:]
        /// The machines whose waits do not end: they sleep, or their process is stopped.
        var stopped: Set<String> = []
        var ended = false
        /// Each machine's repeated work that runs now, by its interval.
        var working: [String: Set<Double>] = [:]
    }

    private let state = NIOLockedValueBox(State())

    var now: Date {
        state.withLockedValue { $0.now }
    }

    /// machine: its Tailscale IP, as two machines can have one name.
    func clock(of machine: String) -> MachineClock {
        MachineClock(machine: machine, all: self)
    }

    /// The moment the next wait of a running machine ends.
    var nextWake: Date? {
        state.withLockedValue { state in
            state.sleepers.values.filter { !state.stopped.contains($0.machine) }.map(\.until).min()
        }
    }

    /// The intervals of the machine's repeated work that runs now.
    func working(_ machine: String) -> Set<Double> {
        state.withLockedValue { $0.working[machine] ?? [] }
    }

    /// The seconds of each time limit of the machine that runs, as that of a call with no answer.
    func timeLimits(_ machine: String) -> [Double] {
        state.withLockedValue { state in
            state.sleepers.values.filter { $0.machine == machine && !$0.repeats }.map(\.seconds)
        }
    }

    func move(to now: Date) {
        change { $0.now = now }
    }

    func stop(_ machine: String) {
        change { $0.stopped.insert(machine) }
    }

    /// Each wait of the machine that ended meanwhile ends now, as after macOS's wake.
    func goOn(_ machine: String) {
        change { $0.stopped.remove(machine) }
    }

    /// Ends every wait, so no task of a test stays behind.
    func end() {
        let left = state.withLockedValue { state in
            state.ended = true
            defer { state.sleepers = [:] }
            return state.sleepers.values
        }
        for sleeper in left {
            sleeper.wake.resume(throwing: CancellationError())
        }
    }

    private func change(_ body: (inout State) -> Void) {
        let due = state.withLockedValue { state in
            body(&state)
            let due = state.sleepers.filter { $1.until <= state.now && !state.stopped.contains($1.machine) }
            for (id, sleeper) in due {
                state.sleepers[id] = nil
                if sleeper.repeats {
                    state.working[sleeper.machine, default: []].insert(sleeper.seconds)
                }
            }
            return due.values
        }
        for sleeper in due {
            sleeper.wake.resume()
        }
    }

    fileprivate func sleep(_ seconds: Double, on machine: String, repeats: Bool) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { wake in
                // A cancel before this point finds no sleeper to end, so the task is asked in the lock.
                let refused = state.withLockedValue { state in
                    if state.ended || Task.isCancelled {
                        return true
                    }
                    state.sleepers[id] = Sleeper(
                        machine: machine, until: state.now.addingTimeInterval(seconds),
                        seconds: seconds, repeats: repeats, wake: wake,
                    )
                    if repeats {
                        state.working[machine]?.remove(seconds)
                    }
                    return false
                }
                if refused {
                    wake.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let sleeper = state.withLockedValue { $0.sleepers.removeValue(forKey: id) }
            sleeper?.wake.resume(throwing: CancellationError())
        }
    }
}

/// The clock as one machine reads it.
struct MachineClock: NodeClock {
    let machine: String
    fileprivate let all: MemoryClock

    var now: Date {
        all.now
    }

    func sleep(_ seconds: Double) async throws {
        try await all.sleep(seconds, on: machine, repeats: false)
    }

    func every(_ seconds: Double, _ work: @Sendable () async -> Void) async {
        while await (try? all.sleep(seconds, on: machine, repeats: true)) != nil {
            await work()
        }
    }
}
