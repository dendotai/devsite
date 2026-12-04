// Hears macOS sleep and wake (#110), so the main machine's node tells the other nodes before this machine stops answering. macOS posts both through NSWorkspace on the main thread's run loop; DEVSITE_SLEEP_LISTENER names a stand-in program in tests, whose lines `sleep` and `wake` the node reads instead.
import AppKit
import Foundation
import NIOConcurrencyHelpers

/// macOS holds the sleep while the observer runs, for up to 30 s; the node needs about half a second to tell the other nodes.
private let holdSeconds = 10.0
private let restartSeconds = 10.0

/// The observers and the stand-in live as long as the process.
private nonisolated(unsafe) let kept = NIOLockedValueBox<[Any]>([])
private let stopped = NIOLockedValueBox(false)

func listenForSleep(env: [String: String], mainMachine: MainMachine) {
    if let standIn = env["DEVSITE_SLEEP_LISTENER"], !standIn.isEmpty {
        return startStandIn(standIn, env: env, mainMachine: mainMachine)
    }
    let center = NSWorkspace.shared.notificationCenter
    let sleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
        let done = DispatchSemaphore(value: 0)
        Task {
            await mainMachine.sleep()
            done.signal()
        }
        _ = done.wait(timeout: .now() + holdSeconds)
    }
    let wake = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
        Task { await mainMachine.wake() }
    }
    kept.withLockedValue { $0 += [sleep, wake] }
}

/// The stand-in prints `sleep` and waits for the node's line, as macOS holds a sleep until the listener lets go.
private func startStandIn(_ program: String, env: [String: String], mainMachine: MainMachine) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.environment = env
    let out = Pipe()
    let input = Pipe()
    process.standardOutput = out
    process.standardInput = input
    process.standardError = FileHandle.nullDevice
    readLines(of: out, answering: input, mainMachine: mainMachine)
    let restart: @Sendable () -> Void = {
        guard !stopped.withLockedValue({ $0 }) else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + restartSeconds) {
            startStandIn(program, env: env, mainMachine: mainMachine)
        }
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
    kept.withLockedValue { $0.append(process) }
}

/// The node stops: the stand-in ends with it and starts no more.
func stopSleepListener() {
    stopped.withLockedValue { $0 = true }
    for case let process as Process in kept.withLockedValue({ $0 }) where process.isRunning {
        process.terminate()
    }
}

/// Each line the stand-in prints: `sleep` waits for the other nodes to be told, then lets the stand-in go on; `wake` reads the route again.
private func readLines(of out: Pipe, answering input: Pipe, mainMachine: MainMachine) {
    let text = NIOLockedValueBox("")
    out.fileHandleForReading.readabilityHandler = { handle in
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
