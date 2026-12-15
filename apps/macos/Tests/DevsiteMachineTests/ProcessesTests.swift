// What devsite reads of a `ps` line for the repairs after a `brew upgrade`.
@testable import DevsiteMachine
import Testing

@Test func `ps lines parse into pid, user, start, and args`() {
    let processes = parseProcesses("  701 me Mon Jan  6 10:00:00 2020 /opt/homebrew/opt/caddy/bin/caddy run\n")
    #expect(processes.count == 1)
    #expect(processes.first?.pid == 701)
    #expect(processes.first?.user == "me")
    #expect(processes.first?.program == "/opt/homebrew/opt/caddy/bin/caddy")
    #expect(processes.first?.args == "/opt/homebrew/opt/caddy/bin/caddy run")
}
