---
status: accepted
---

# The devsite node is a Swift program on SwiftNIO, small enough to run all day

## Context and Problem Statement

The devsite node runs all day on every machine. Written in TypeScript and compiled with `bun build --compile`, it is a 101 MB file that holds about 32 MB of memory when idle (#186). A minimal HTTP server in Swift holds about 7 MB. The node serves HTTP/1.1 on `127.0.0.1` and on the Tailscale IPs, streams bodies both ways, keeps `GET /heartbeats` open, passes WebSocket upgrades through as raw bytes, and relays to the other machine's Caddy over TLS checked against Caddy's CA root (ADR 0005). Network.framework has no HTTP server or HTTP parser.

## Considered Options

- **A Swift node on SwiftNIO**
- **The TypeScript node compiled with bun**: the file size and the idle memory above, a rewritten `LC_UUID` and five hardened-runtime exceptions to pass notarization, and an `osascript` child to hear sleep (#186).
- **A node in Rust**: a second language beside the Vite plugin, which stays JavaScript, and an npm setup per platform (#112).
- **Network.framework alone**: devsite would own an HTTP/1.1 parser (chunked bodies, keep-alive, upgrades), the code every dev server's traffic goes through; SwiftNIO's parser is llhttp, the one Node.js uses.
- **Hummingbird 2**: a web framework on SwiftNIO that adds dependencies and routing the node does not need.
- **For the API contract, a JSON Schema per route**: a third copy of each answer type, which both sides would still need tests to follow.
- **For the API contract, types generated from one side**: a code generator in the build for about 6 answer types.

## Decision Outcome

Chosen option: "A Swift node on SwiftNIO", because a native program takes a few MB on disk and in memory and calls macOS directly, and SwiftNIO brings a proven HTTP parser that devsite does not have to own.

- The node is a Swift program in `apps/macos`, built on SwiftNIO: `NIOHTTP1` serves the API, the peer API, and the proxy; `NIOTransportServices` opens the TLS connection to the other machine's Caddy through Network.framework's TLS.
- The Swift tests of the node are the contract of what its HTTP API does (`NodeApiTests.swift`, `BrowserRequestTests.swift`, `PeerTests.swift`, `PeerPortTests.swift`, and the relay's files in `apps/macos/Tests/DevsiteNodeTests`): they ask a whole node over HTTP, as the Vite plugin, `init`, `doctor`, Caddy, and the other machines' nodes do. The npm package's tests that start the real node cover what the package uses: a project's registration, a refused name, the stop, and the version answer; `DEVSITE_TEST_NODE` names the node they start. The answer types (`Status`, `PeerState`, `RouteState`) have one Swift declaration, in `apps/macos/Sources/DevsiteNodeApi`, which the node writes and the setup reads. The npm package keeps them as client types, in `src/node-api.ts`. The tests of both languages read one file of sample values, `packages/devsite/tests/node-api-samples.json`, so the two cannot drift apart.
- The Swift node is the only one: `init` installs the app that holds it (#179), and the npm package holds no node (#192). The node hears sleep through `NSWorkspace`.
- The node is tested in Swift Testing, in `apps/macos`, which the root `test` script reaches through `scripts/run-in-every-app.mjs`, because `apps/macos` has no `package.json`. A test of several machines runs whole nodes in one process, and gives each one its tailnet, its secret, the split DNS API, the sleep events, the check that the machine serves `.internal` names, and the clock in memory (`Tests/DevsiteNodeTests/TestMachines.swift`). `NodeProcessTests.swift` starts the node as a process, for what only a process shows: a signal, a taken port, and the start after an update.
- The node stores and reads the Tailscale secret with a direct Keychain call (#180). The item trusts the node's program alone, with devsite's Team ID as its partition, so only devsite's signed app reads the secret with no prompt. An item that `/usr/bin/security` stored trusts only that program, and the node cannot read it, because a prompt would show with no one present.
- The Swift setup follows the one in the io app: SwiftFormat (`.swiftformat`) and SwiftLint (`.swiftlint.yml`) through `maintenance/code-style/format-swift.sh`, `lint-swift.sh`, and `analyze-swift.sh`, the tools at pinned versions from `maintenance/tools/install-tools.sh`, and the CI jobs `format-swift` and `lint-swift`. devsite is public, so these jobs run on GitHub's macOS runners.

### Consequences

- Good, because the node is a 9.1 MB file with a memory footprint of 6.2 MB when idle, against 17 MB for the bun-compiled node by the same measure (#186). A minimal SwiftNIO server measured 7.2 MB on disk and 7.7 MB of idle memory.
- Bad, because SwiftNIO is a dependency to keep up to date, which Renovate does.
