// The time the node reads and waits by. A test gives a node a clock the test moves, so a wait of 6 s costs none.
import Foundation

package protocol NodeClock: Sendable {
    var now: Date { get }
    /// Returns after the seconds; throws once its task is cancelled.
    func sleep(_ seconds: Double) async throws
    /// Waits the seconds, works, and starts again, until its task is cancelled.
    func every(_ seconds: Double, _ work: @Sendable () async -> Void) async
}

/// This machine's time, which goes on while the machine sleeps.
package struct MacClock: NodeClock {
    package var now: Date {
        Date()
    }

    package init() {}

    package func sleep(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }

    package func every(_ seconds: Double, _ work: @Sendable () async -> Void) async {
        while await (try? sleep(seconds)) != nil {
            await work()
        }
    }
}
