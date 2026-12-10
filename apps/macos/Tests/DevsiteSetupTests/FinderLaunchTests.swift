// A launch of devsite.app from Finder: `devsite opened-from-finder` over a scratch machine (Tests/DevsiteSetupTests/Machine.swift), with a stand-in `open`.
@testable import DevsiteSetup
import Foundation
import Testing

private func openCalls(_ result: Run) -> [String] {
    result.calls.filter { $0.hasPrefix("open ") }
}

@Test func `every check green: the launch only registers the devsite node`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.fake("open", "exit 0")
    let result = machine.run(["opened-from-finder"])
    let app = "\(machine.systemRoot)/Applications/devsite.app"
    #expect(openCalls(result) == ["open -n -a \(app) --args register"])
    #expect(result.status == 0)
}

@Test func `a red check: the launch opens Terminal with devsite setup`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    machine.fake("open", "exit 0")
    let result = machine.run(["opened-from-finder"])
    let app = "\(machine.systemRoot)/Applications/devsite.app"
    #expect(openCalls(result) == ["open -a Terminal \(app)/Contents/Resources/devsite setup.command"])
    #expect(result.status == 0)
}

@Test func `a copy outside /Applications: a red check opens that copy's setup, which /Applications may lack`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    let copy = "\(machine.dir)/Downloads/devsite.app"
    machine.env["DEVSITE_PROGRAM"] = "\(copy)/Contents/MacOS/devsite"
    machine.fake("open", "exit 0")
    let result = machine.run(["opened-from-finder"])
    #expect(openCalls(result) == ["open -a Terminal \(copy)/Contents/Resources/devsite setup.command"])
}

@Test func `a settings file the setup cannot read: the launch opens Terminal, where the setup says why`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    write("{", to: "\(machine.home)/Library/Application Support/devsite/config.json")
    machine.fake("open", "exit 0")
    let result = machine.run(["opened-from-finder"])
    #expect(openCalls(result).first?.hasPrefix("open -a Terminal ") == true)
}

private let setupScriptSource = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(setupScriptName).path

private func runSetupScript(devsiteExit: Int) throws -> String {
    let dir = NSTemporaryDirectory() + "setup-script-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: dir) }
    for part in ["Resources", "MacOS"] {
        try FileManager.default.createDirectory(atPath: "\(dir)/\(part)", withIntermediateDirectories: true)
    }
    try FileManager.default.copyItem(atPath: setupScriptSource, toPath: "\(dir)/Resources/\(setupScriptName)")
    write("#!/bin/sh\necho 'setup output'\nexit \(devsiteExit)\n", to: "\(dir)/MacOS/devsite")
    chmod("\(dir)/MacOS/devsite", 0o755)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["\(dir)/Resources/\(setupScriptName)"]
    let out = Pipe()
    process.standardOutput = out
    try process.run()
    let text = String(bytes: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    process.waitUntilExit()
    return text
}

/// The Terminal window of a launch from Finder ends with what to do next, because Terminal keeps it open after the script exits.
@Test func `the setup script tells the user to close the window when the setup finished`() throws {
    let text = try runSetupScript(devsiteExit: 0)
    #expect(text.hasSuffix("setup output\n\ndevsite is set up. Close this window with Cmd-W.\n"))
}

@Test func `the setup script tells the user to read the lines above when the setup did not finish`() throws {
    let text = try runSetupScript(devsiteExit: 1)
    #expect(text
        .hasSuffix(
            "setup output\n\nThe setup did not finish. Read the lines above, then close this window with Cmd-W.\n",
        ))
}
