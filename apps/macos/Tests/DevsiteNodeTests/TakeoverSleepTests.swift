// The sleep of a machine and the split DNS route (#110).
import AppKit
@testable import DevsiteMainMachine
@testable import DevsiteNode
import DevsiteNodeApi
import DevsitePeers
import Foundation
import NIOConcurrencyHelpers
import Testing

@Suite(.serialized) struct SleepOfAMachine {
    @Test func `a main machine that sleeps follows the new main machine after its wake`() async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, _ in
            let slept = machines.clock.now
            try await machines.sleep(main)
            #expect(await eventually(within: 30) { machines.dns.writes.map(\.ip) == [macMini.ip] })
            #expect(machines.dns.writes.first?.moment == slept)
            try await machines.pass(600)
            try await machines.wake(main)
            try await machines.pass(10)
            #expect(try await main.route() == .following(macMini))
            #expect(machines.dns.writes.map(\.ip) == [macMini.ip])
        }
    }

    @Test func `a main machine that sleeps with no machine to take over is the main machine again after its wake`(
    ) async throws {
        try await TestMachines.run(route: [macBook.ip]) { machines in
            machines.add(macBook)
            machines.add(macMini)
            let main = try await machines.start(macBook)
            try await machines.start(macMini, secret: nil)
            try await machines.sleep(main)
            try await machines.pass(600)
            try await machines.wake(main)
            try await machines.pass(10)
            #expect(try await main.route() == .main(ip: macBook.ip))
            #expect(machines.dns.writes.isEmpty)
        }
    }

    @Test func `a machine that goes to sleep while it takes over writes no route`() async throws {
        try await twoMachines(route: [macBook.ip]) { machines, main, other in
            let reads = machines.dns.reads
            // The vote reads the route again before it writes; the sleep comes during that read.
            machines.dns.gate.hold()
            try await machines.stop(main)
            #expect(await eventually(within: 30) { machines.dns.gate.isHolding })
            await other.sleepEvents.sleep()
            machines.dns.gate.release()
            try await machines.pass(4 * heartbeat)
            #expect(machines.dns.reads > reads)
            #expect(machines.dns.writes.isEmpty)
            #expect(try await other.route() == .unknown(why: "this machine goes to sleep"))
        }
    }

    @Test func `a machine that goes to sleep closes its connection for heartbeats to the main machine`() async throws {
        try await twoMachines(route: [macBook.ip]) { _, main, other in
            #expect(await main.node.mainMachine.followers.count == 1)
            await other.sleepEvents.sleep()
            #expect(await eventually(within: 30) { await main.node.mainMachine.followers.isEmpty })
        }
    }

    @Test func `a machine that goes to sleep does not vote for itself`() async throws {
        try await TestMachines.run(route: [macBook.ip]) { machines in
            machines.add(macBook)
            let machine = try await machines.start(macBook)
            #expect(await machine.node.mainMachine.canWrite())
            await machine.sleepEvents.sleep()
            #expect(await !machine.node.mainMachine.canWrite())
            await machine.sleepEvents.wake()
            #expect(await machine.node.mainMachine.canWrite())
        }
    }
}

/// Posts on a thread that runs no Swift task, as macOS does: the sleep blocks it until the node's task ends.
private func post(_ name: Notification.Name) async {
    await withCheckedContinuation { posted in
        Thread.detachNewThread {
            NSWorkspace.shared.notificationCenter.post(name: name, object: nil)
            posted.resume()
        }
    }
}

@Test func `macOS's sleep waits until the node told the others, its wake reaches the node, and a stop ends both`(
) async {
    let heard = NIOLockedValueBox<[String]>([])
    // Longer than the node holds it, as a busy runner can take long to start a task.
    let events = MacSleepEvents(holdSeconds: 60)
    events.start(
        sleep: {
            await Task.yield()
            heard.withLockedValue { $0.append("sleep") }
        },
        wake: { heard.withLockedValue { $0.append("wake") } },
    )
    await post(NSWorkspace.willSleepNotification)
    #expect(heard.withLockedValue { $0 } == ["sleep"])
    await post(NSWorkspace.didWakeNotification)
    #expect(await eventually(within: 30) { heard.withLockedValue { $0 } == ["sleep", "wake"] })
    events.stop()
    await post(NSWorkspace.willSleepNotification)
    #expect(heard.withLockedValue { $0 } == ["sleep", "wake"])
}
