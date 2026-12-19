@testable import DevsitePeers
import Testing

@Test(arguments: [("::ffff:100.90.1.2", "100.90.1.2"), ("100.90.1.2", "100.90.1.2"), ("fd7a::1", "fd7a::1")])
func `peer address drops the IPv4-mapped prefix`(address: String, ip: String) {
    #expect(peerAddress(address) == ip)
}
