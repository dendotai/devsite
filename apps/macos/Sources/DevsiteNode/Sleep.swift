// macOS's sleep and wake (#110), so the main machine's node tells the other nodes before this machine stops answering.
import AppKit
import Foundation
import NIOConcurrencyHelpers

package protocol SleepEvents: Sendable {
    /// The machine sleeps only once `sleep` returns.
    func start(sleep: @escaping @Sendable () async -> Void, wake: @escaping @Sendable () async -> Void)
    func stop()
}

/// macOS posts both events through NSWorkspace on the main thread's run loop.
package final class MacSleepEvents: SleepEvents {
    private struct Observers: @unchecked Sendable {
        /// Read and changed only in the lock.
        var held: [any NSObjectProtocol] = []
    }

    private let observers = NIOLockedValueBox(Observers())

    private let holdSeconds: Double

    /// holdSeconds: the longest the node holds the sleep. macOS lets it, for up to 30 s.
    package init(holdSeconds: Double) {
        self.holdSeconds = holdSeconds
    }

    package func start(sleep: @escaping @Sendable () async -> Void, wake: @escaping @Sendable () async -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        let willSleep = center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil,
        ) { [holdSeconds] _ in
            let done = DispatchSemaphore(value: 0)
            Task {
                await sleep()
                done.signal()
            }
            _ = done.wait(timeout: .now() + holdSeconds)
        }
        let didWake = center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil,
        ) { _ in
            Task { await wake() }
        }
        observers.withLockedValue { $0.held = [willSleep, didWake] }
    }

    package func stop() {
        let held = observers.withLockedValue { observers in
            defer { observers.held = [] }
            return observers.held
        }
        for observer in held {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }
}
