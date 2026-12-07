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

@Test func `the script Terminal runs starts the app's devsite setup`() throws {
    let script = try String(
        contentsOfFile: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../\(setupScriptName)").path,
        encoding: .utf8,
    )
    #expect(script.contains("exec \"$(dirname \"$0\")/../MacOS/devsite\" setup"))
}
