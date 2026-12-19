// `devsite doctor`'s checks of devsite's dnsmasq install (#252): the macOS firewall lets it through, and the installed watcher and LaunchDaemon are the ones this devsite writes.
@testable import DevsiteDaemons
@testable import DevsiteSetup
import Foundation
import Testing

/// A set-up machine with devsite's dnsmasq files as this devsite writes them.
private func doctor(_ net: DnsNet, setUp: (Machine) throws -> Void) throws -> (Machine, Run) {
    let machine = Machine()
    try machine.caddyRuns(routes: [nodeRoute()])
    try machine.nodeAnswers()
    machine.tailnet(net)
    machine.dnsmasqFiles(tailscaleIp)
    try setUp(machine)
    return (machine, machine.run())
}

/// Homebrew's dnsmasq, and a macOS firewall that is on and lists `firewall`; the Cellar path the firewall keys. running: devsite's dnsmasq runs, as pgrep finds it.
private func dnsmasqBehindFirewall(_ machine: Machine, running: Bool = true,
                                   firewall: (String) -> String) throws -> String
{
    let real = try homebrewDnsmasq(prefix: machine.prefix, program: nil).real
    machine.fake("pgrep", running ? "exit 0" : "exit 1")
    machine.fake("/usr/libexec/ApplicationFirewall/socketfilterfw", """
    case "$1" in
    --getglobalstate) echo 'Firewall is enabled. (State = 1)' ;;
    --listapps) printf '\(firewall(real))\(machine.caddyAllowedEntry)' ;;
    esac
    """)
    return real
}

@Test func `a firewall that does not list dnsmasq: doctor names the firewall as the cause of no answer`() throws {
    var real = ""
    let (_, result) = try doctor(DnsNet(dig: nil, resolver: nil)) { real = try dnsmasqBehindFirewall($0) { _ in "" } }
    #expect(result.stdout.contains(
        "✗ dnsmasq on the Tailscale IP (\(tailscaleIp)) answers .internal with it — "
            + "no answer: the macOS firewall blocks it",
    ))
    #expect(result.stdout.contains(
        "✗ the macOS firewall lets other machines reach devsite's dnsmasq — it does not list \(real)",
    ))
    #expect(result.status == 1)
}

@Test func `a firewall that does not list a dnsmasq that is not running: the dnsmasq line names no cause`() throws {
    let (_, result) = try doctor(DnsNet(dig: nil, resolver: nil)) {
        _ = try dnsmasqBehindFirewall($0, running: false) { _ in "" }
    }
    #expect(result.stdout
        .contains("✗ dnsmasq on the Tailscale IP (\(tailscaleIp)) answers .internal with it — no answer\n"))
    #expect(result.stdout.contains("✗ the macOS firewall lets other machines reach devsite's dnsmasq"))
}

@Test func `a firewall that lists dnsmasq as blocked: red, naming the block`() throws {
    var real = ""
    let (_, result) = try doctor(DnsNet(dig: nil, resolver: nil)) {
        real = try dnsmasqBehindFirewall($0) { "1 : \($0) \\n\\t(Block incoming connections)\\n" }
    }
    #expect(result.stdout.contains(
        "✗ the macOS firewall lets other machines reach devsite's dnsmasq — it blocks \(real)",
    ))
}

@Test func `a firewall that allows dnsmasq's Cellar path: green`() throws {
    let (_, result) = try doctor(DnsNet()) {
        _ = try dnsmasqBehindFirewall($0) { "1 : \($0) \\n\\t(Allow incoming connections)\\n" }
    }
    #expect(result.stdout.contains("✓ the macOS firewall lets other machines reach devsite's dnsmasq"))
    #expect(result.status == 0)
}

@Test func `a dnsmasq watcher from another devsite version: red, with init as the fix`() throws {
    let (machine, result) = try doctor(DnsNet()) {
        write(
            "#!/bin/zsh -f\n# an older watcher\n",
            to: "\($0.systemRoot)/Library/Application Support/devsite/dnsmasq-watcher.zsh",
        )
    }
    let watcher = "\(machine.systemRoot)/Library/Application Support/devsite/dnsmasq-watcher.zsh"
    #expect(result.stdout.contains(
        "✗ devsite's dnsmasq watcher and LaunchDaemon are up to date — \(watcher) is from another devsite version",
    ))
    #expect(result.status == 1)
}

@Test func `a dnsmasq watcher as this devsite writes it: green`() throws {
    let (_, result) = try doctor(DnsNet()) {
        write(renderDnsmasqWatcher(), to: "\($0.systemRoot)/Library/Application Support/devsite/dnsmasq-watcher.zsh")
    }
    #expect(result.stdout.contains("✓ devsite's dnsmasq watcher and LaunchDaemon are up to date"))
    #expect(result.status == 0)
}
