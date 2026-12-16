// One rule for every DEVSITE_* variable: an empty value, and one of the wrong kind, counts as not set.
import DevsiteMachine
import Testing

@Test func `an empty variable counts as not set`() {
    let env = ["DEVSITE_UID": "", "DEVSITE_NODE": "", "DEVSITE_RELAY_SILENCE_MS": "", "DEVSITE_CADDY_AT": ""].devsite
    #expect(env.userId == nil)
    #expect(env.node == nil)
    #expect(env.relaySilence == nil)
    #expect(env.caddyAt == nil)
}

@Test func `a value of the wrong kind counts as not set`() {
    let env = [
        "DEVSITE_UID": "me", "DEVSITE_RELAY_SILENCE_MS": "-5", "DEVSITE_PEER_PORT": "70000", "DEVSITE_CADDY_AT": "x",
        "DEVSITE_DNSMASQ_AT": "127.0.0.1:70000",
    ].devsite
    #expect(env.userId == nil)
    #expect(env.relaySilence == nil)
    #expect(env.peerPort == nil)
    #expect(env.caddyAt == nil)
    #expect(env.dnsmasqAt == nil)
}

@Test func `a wait is given in milliseconds, and an IPv6 address in brackets`() {
    let env = ["DEVSITE_RELAY_SILENCE_MS": "250", "DEVSITE_CADDY_AT": "[::1]:9", "DEVSITE_UID": "0"].devsite
    #expect(env.relaySilence == 0.25)
    #expect(env.caddyAt?.host == "::1")
    #expect(env.caddyAt?.port == 9)
    #expect(env.userId == 0)
}
