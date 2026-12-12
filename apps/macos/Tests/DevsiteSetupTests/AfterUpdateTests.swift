// The devsite node's start after an update: `devsite after-update` over a scratch machine (Tests/DevsiteSetupTests/Machine.swift), with the stand-in `open` of the Finder launch tests.
@testable import DevsiteSetup
import Foundation
import Testing

private extension Machine {
    var marker: String {
        "\(home)/Library/Application Support/devsite/update-installed"
    }

    var shownSteps: String {
        "\(home)/Library/Application Support/devsite/setup-steps-shown"
    }

    func updateInstalled() {
        write("", to: marker)
    }
}

private func openCalls(_ result: Run) -> [String] {
    result.calls.filter { $0.hasPrefix("open ") }
}

private let nodeStep = "the devsite node answers on 127.0.0.1:"

@Test func `the marker and every check green: no Terminal, and the marker is gone`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.fake("open", "exit 0")
    machine.updateInstalled()
    let result = machine.run(["after-update"])
    #expect(openCalls(result) == [])
    #expect(!FileManager.default.fileExists(atPath: machine.marker))
    #expect(result.status == 0)
}

@Test func `the marker and a red check with a new step: Terminal opens once, and the step is recorded`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    machine.fake("open", "exit 0")
    machine.updateInstalled()
    let result = machine.run(["after-update"])
    let app = "\(machine.systemRoot)/Applications/devsite.app"
    #expect(openCalls(result) == ["open -a Terminal \(app)/Contents/Resources/devsite setup.command"])
    let shown = try String(contentsOfFile: machine.shownSteps, encoding: .utf8)
    #expect(shown.hasPrefix(nodeStep))
    #expect(!FileManager.default.fileExists(atPath: machine.marker))
    #expect(result.status == 0)
}

@Test func `the marker and a red check whose step was shown before: no Terminal`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    machine.fake("open", "exit 0")
    machine.updateInstalled()
    _ = machine.run(["after-update"])
    let shown = try String(contentsOfFile: machine.shownSteps, encoding: .utf8)
    machine.updateInstalled()
    let result = machine.run(["after-update"])
    #expect(openCalls(result) == [])
    #expect(try String(contentsOfFile: machine.shownSteps, encoding: .utf8) == shown)
    #expect(!FileManager.default.fileExists(atPath: machine.marker))
}

@Test func `open fails: the step is not recorded, so the next update shows it`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    machine.fake("open", "exit 1")
    machine.updateInstalled()
    let result = machine.run(["after-update"])
    #expect(openCalls(result).count == 1)
    #expect(!FileManager.default.fileExists(atPath: machine.shownSteps))
    #expect(result.status == 1)
}

@Test func `no marker: the start runs no check and opens nothing`() throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    machine.fake("open", "exit 0")
    let result = machine.run(["after-update"])
    #expect(result.calls == [])
    #expect(!FileManager.default.fileExists(atPath: machine.shownSteps))
    #expect(result.status == 0)
}

@Test func `a Finder launch with the marker still opens Terminal for a step shown before, and leaves the marker`(
) throws {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    machine.fake("open", "exit 0")
    machine.updateInstalled()
    _ = machine.run(["after-update"])
    machine.updateInstalled()
    let result = machine.run(["opened-from-finder"])
    #expect(openCalls(result).count == 1)
    #expect(FileManager.default.fileExists(atPath: machine.marker))
}
