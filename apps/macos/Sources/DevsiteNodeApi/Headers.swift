/// Each call between nodes carries this number, and each answer carries the answering node's; a node on another number shows in `doctor`.
package let peerProtocol = 1
package let protocolHeader = "devsite-protocol"

/// The receiving node serves a request with this header from its own projects only, so two nodes never pass one request back and forth.
package let relayedHeader = "devsite-relayed"

/// The node's version, on the answer to a start from a project with a newer devsite, so `bun dev` says the node updates now (ADR 0008).
package let updateHeader = "devsite-update"

/// The directory of an earlier dev server of the name that still runs, percent-encoded, as a header holds ASCII only.
package let alsoInHeader = "devsite-also-in"
