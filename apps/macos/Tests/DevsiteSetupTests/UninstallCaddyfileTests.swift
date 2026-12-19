// `devsite uninstall` scenarios for devsite's lines in a Caddyfile and devsite.d: the diff, the question, the lines of the user's own that stay, Caddyfile.pre-devsite, and a root Caddy's one sudo call. The built program runs over the scratch machine of Tests/DevsiteSetupTests/UninstallMachine.swift.
import DevsiteMachine
@testable import DevsiteSetup
import Foundation
import Testing

@Test func `uninstall shows the diff of devsite's Caddyfile lines; a y deletes them and devsite.d and reloads Caddy`(
) throws {
    let devsite = try UninstallMachine()
    devsite.caddyRuns()
    let machine = devsite.machine
    let previous = devsite.caddyfileText
    let result = devsite.uninstall()
    #expect(result.status == 0)
    let plan = before(caddyQuestion, in: afterOwnFiles(result.stdout))
    #expect(plan.contains("-import devsite.d/*.caddy # devsite"))
    #expect(plan.contains("-\ton_demand_tls {"))
    #expect(plan.contains("-\tstorage file_system {"))
    #expect(plan.contains(machine.devsiteDir))
    #expect(plan
        .contains("The diff (relative paths are in \((machine.caddyfile as NSString).deletingLastPathComponent))"))
    #expect(result.stdout.contains("\n  Step 3 of 3: reload Caddy"))
    #expect(devsite.caddyfileText == "\n")
    #expect(!FileManager.default.fileExists(atPath: machine.devsiteDir))
    #expect(readText("\(machine.caddyfile).bak") == previous)
    #expect(result.calls.contains("caddy reload --config \(machine.caddyfile) --adapter caddyfile"))
}

@Test func `uninstall deletes only devsite's lines from a Caddyfile of the user's own`() throws {
    let devsite = try UninstallMachine(DevsiteParts(caddyfile: """
    {
    \temail dev@example.com
    \tstorage file_system {
    \t\troot "STORAGE"
    \t}
    \t# devsite: Caddy asks the devsite node before it signs a certificate for a name.
    \ton_demand_tls {
    \t\task http://127.0.0.1:47380/tls-allowed
    \t}
    }

    import devsite.d/*.caddy # devsite

    app.localhost {
    \timport devsite-guard
    \treverse_proxy localhost:3000
    }

    """))
    let result = devsite.uninstall()
    #expect(result.status == 0)
    #expect(devsite.caddyfileText == """
    {
    \temail dev@example.com
    \tstorage file_system {
    \t\troot "\(devsite.machine.storage)"
    \t}
    }

    app.localhost {
    \treverse_proxy localhost:3000
    }

    """)
}

@Test func `uninstall deletes devsite's storage pin from the global block, and the user's own ask stays`(
) throws {
    let devsite = try UninstallMachine(DevsiteParts(caddyfile: """
    {
    \temail dev@example.com
    \ton_demand_tls {
    \t\task http://127.0.0.1:9000/mine
    \t}
    \t# Pin PKI storage so Caddy's local CA is the SAME no matter how Caddy runs
    \t# it (the always-on service vs a foreground process). Every device trusts
    \t# this one CA root: STORAGE/pki/authorities/local/root.crt
    \tstorage file_system {
    \t\troot "STORAGE"
    \t}
    }

    import devsite.d/*.caddy # devsite

    """))
    _ = devsite.uninstall()
    #expect(devsite.caddyfileText == """
    {
    \temail dev@example.com
    \ton_demand_tls {
    \t\task http://127.0.0.1:9000/mine
    \t}
    }

    """)
}

@Test func `uninstall never restores Caddyfile.pre-devsite, and its closing message names it`() throws {
    let devsite = try UninstallMachine()
    let first = "\(devsite.machine.caddyfile).pre-devsite"
    write("{\n\tdefault_bind 127.0.0.1\n}\n", to: first)
    let result = devsite.uninstall()
    #expect(result.status == 0)
    #expect(readText(first) == "{\n\tdefault_bind 127.0.0.1\n}\n")
    #expect(devsite.caddyfileText == "\n")
    let closing = from(caddyQuestion, in: result.stdout)
    #expect(closing.contains(first))
    #expect(closing.contains("default_bind"))
}

@Test func `uninstall answered n at the Caddy question keeps the Caddy config, and the rest still runs`() throws {
    let devsite = try UninstallMachine()
    devsite.caddyRuns()
    let previous = devsite.caddyfileText
    let result = devsite.uninstall(["y", "n"])
    #expect(result.status == 0)
    #expect(devsite.caddyfileText == previous)
    #expect(FileManager.default.fileExists(atPath: devsite.machine.devsiteDir))
    #expect(!result.programs.contains("caddy"))
    #expect(!FileManager.default.fileExists(atPath: devsite.supportDir))
    #expect(!devsite.secretKept)
    #expect(from(caddyQuestion, in: result.stdout).contains("Your Caddy config stays as it is."))
}

@Test func `uninstall on a machine with only devsite's Caddy config asks only the Caddy question`() throws {
    let devsite = try caddyConfigOnly()
    let result = devsite.uninstall(["y"])
    #expect(result.status == 0)
    #expect(!result.stdout.contains(removeQuestion))
    #expect(result.stdout.contains(caddyQuestion))
    #expect(devsite.caddyfileText == "\n")
    #expect(!FileManager.default.fileExists(atPath: devsite.machine.devsiteDir))
}

@Test func `uninstall runs the Caddy steps of a root Caddy in one sudo call, the way the setup does`() throws {
    let devsite = try UninstallMachine(DevsiteParts(dnsmasq: false))
    devsite.caddyRuns(user: "root", config: devsite.machine.caddyfile)
    devsite.sudoRecordsOnly()
    let previous = devsite.caddyfileText
    let result = devsite.uninstall()
    #expect(result.status == 0)
    let scripts = devsite.sudoScripts
    #expect(scripts.count == 1)
    let script = scripts.first ?? ""
    let caddyfile = devsite.machine.caddyfile
    #expect(script.contains("cp \(caddyfile) \(caddyfile).bak"))
    let copyBack = try Regex("cp \\S+ \(NSRegularExpression.escapedPattern(for: caddyfile))(;| |$)")
    #expect(script.contains(copyBack))
    #expect(script.contains("rm -rf \(devsite.machine.devsiteDir)"))
    #expect(script.contains("caddy reload --config \(caddyfile) --adapter caddyfile"))
    let removal = try #require(script.range(of: "rm -rf"))
    let reload = try #require(script.range(of: "caddy reload"))
    #expect(removal.lowerBound < reload.lowerBound)
    // The recording sudo runs nothing, so the root-owned files stay as they were.
    #expect(devsite.caddyfileText == previous)
}

@Test func `uninstall deletes an import devsite-guard line with a comment, as the setup counts it as guarded`() throws {
    let guarded = "import devsite.d/*.caddy # devsite\n\napp.localhost {\n"
        + "\timport devsite-guard # LAN\n\trespond ok\n}\n"
    let devsite = try UninstallMachine(DevsiteParts(caddyfile: guarded))
    _ = devsite.uninstall()
    #expect(devsite.caddyfileText == "app.localhost {\n\trespond ok\n}\n")
}

@Test func `uninstall keeps a storage line that Caddyfile.pre-devsite shows was the user's`(
) throws {
    let devsite = try UninstallMachine()
    let storage = devsite.machine.storage
    write(
        "{\n\tstorage file_system {\n\t\troot \"\(storage)\"\n\t}\n}\n",
        to: "\(devsite.machine.caddyfile).pre-devsite",
    )
    _ = devsite.uninstall()
    #expect(devsite.caddyfileText == "{\n\tstorage file_system {\n\t\troot \"\(storage)\"\n\t}\n}\n")
}
