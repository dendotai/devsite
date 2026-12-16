// Hears macOS sleep and wake (#110), so the main machine's node tells the other nodes before this machine stops answering. macOS posts both through NSWorkspace on the main thread's run loop; in tests a stand-in program prints the lines `sleep` and `wake`, which the node reads instead.
import AppKit
import DevsiteMachine
import Foundation
import NIOConcurrencyHelpers

/// macOS holds the sleep while the observer runs, for up to 30 s; the node needs about half a second to tell the other nodes.
private let holdSeconds = 10.0
private let restartSeconds = 10.0

/// Tells the main machine's part of one node each sleep and wake.
final class SleepListener: Sendable {
    private struct State: @unchecked Sendable {
        /// Read and changed only in the lock.
        var observers: [any NSObjectProtocol] = []
        var standIn: Process?
        var stopped = false
    }

    private let env: [String: String]
    private let mainMachine: MainMachine
    private let state = NIOLockedValueBox(State())

    init(env: [String: String], mainMachine: MainMachine) {
        self.env = env
        self.mainMachine = mainMachine
    }

    func start() {
        if let program = env.devsite.sleepListener {
            return startStandIn(program)
        }
        let center = NSWorkspace.shared.notificationCenter
        let sleep = center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil,
        ) { [mainMachine] _ in
            let done = DispatchSemaphore(value: 0)
            Task {
                await mainMachine.sleep()
                done.signal()
            }
            _ = done.wait(timeout: .now() + holdSeconds)
        }
        let wake = center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil,
        ) { [mainMachine] _ in
            Task { await mainMachine.wake() }
        }
        state.withLockedValue { $0.observers = [sleep, wake] }
    }

    /// The stand-in prints `sleep` and waits for the node's line, as macOS holds a sleep until the listener lets go.
    private func startStandIn(_ program: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.environment = env
        let out = Pipe()
        let input = Pipe()
        process.standardOutput = out
        process.standardInput = input
        process.standardError = FileHandle.nullDevice
        readLines(of: out, answering: input)
        let restart: @Sendable () -> Void = {
            guard !self.state.withLockedValue({ $0.stopped }) else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + restartSeconds) { self.startStandIn(program) }
        }
        process.terminationHandler = { _ in
            logError("the sleep listener ended; it starts again in 10 s")
            restart()
        }
        do {
            try process.run()
        } catch {
            logError("cannot start the sleep listener \(program) (\(error)); it starts again in 10 s")
            return restart()
        }
        state.withLockedValue { $0.standIn = process }
    }

    /// The node stops: the observers leave, and the stand-in ends with it and starts no more.
    func stop() {
        let (observers, standIn) = state.withLockedValue { state in
            state.stopped = true
            defer { state.observers = [] }
            return (state.observers, state.standIn)
        }
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let standIn, standIn.isRunning {
            standIn.terminate()
        }
    }

    /// Each line the stand-in prints: `sleep` waits for the other nodes to be told, then lets the stand-in go on; `wake` reads the route again.
    private func readLines(of out: Pipe, answering input: Pipe) {
        let text = NIOLockedValueBox("")
        out.fileHandleForReading.readabilityHandler = { [mainMachine] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let lines = text.withLockedValue { text in
                text += String(bytes: data, encoding: .utf8) ?? ""
                var lines: [String] = []
                while let newline = text.firstIndex(of: "\n") {
                    lines.append(String(text[..<newline]))
                    text = String(text[text.index(after: newline)...])
                }
                return lines
            }
            for line in lines {
                if line == "sleep" {
                    let writer = input.fileHandleForWriting
                    Task {
                        await mainMachine.sleep()
                        try? writer.write(contentsOf: Data("ok\n".utf8))
                    }
                }
                if line == "wake" {
                    Task { await mainMachine.wake() }
                }
            }
        }
    }
}
