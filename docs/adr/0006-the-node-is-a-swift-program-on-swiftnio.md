# ADR 0006 — the devsite node is a Swift program on SwiftNIO

## Status

Accepted (2026-12-02).

## Context

The devsite node in `devsite.app` is the TypeScript node compiled with `bun build --compile`: a 101 MB file that holds about 32 MB of memory when idle (#186). A minimal HTTP server in Swift holds about 7 MB. The node serves HTTP/1.1 on `127.0.0.1` and on the Tailscale IPs, streams bodies both ways, keeps `GET /heartbeats` open, passes WebSocket upgrades through as raw bytes, and relays to the other machine's Caddy over TLS checked against Caddy's CA root (ADR 0005). Network.framework has no HTTP server or HTTP parser.

## Decision

- The node is a Swift program in `apps/macos`, built on SwiftNIO: `NIOHTTP1` serves the API, the peer API, and the proxy; `NIOTransportServices` opens the TLS connection to the other machine's Caddy through Network.framework's TLS.
- The Swift tests of the node are the contract of what its HTTP API does (`NodeApiTests.swift`, `BrowserRequestTests.swift`, `PeerTests.swift`, `PeerPortTests.swift`, and the two relay files in `apps/macos/Tests/DevsiteNodeTests`): they ask a whole node over HTTP, as the Vite plugin, `init`, `doctor`, Caddy, and the other machines' nodes do. The npm package's tests that start the real node cover what the package uses: a project's registration, a refused name, the stop, and the version answer; `DEVSITE_TEST_NODE` names the node they start. The answer types (`Status`, `PeerState`, `RouteState`) have one Swift declaration, in `apps/macos/Sources/DevsiteNodeApi`, which the node writes and the setup reads. The npm package keeps them as client types, in `src/node-api.ts`. The tests of both languages read one file of sample values, `packages/devsite/tests/node-api-samples.json`, so the two cannot drift apart.
- The TypeScript node is deleted once `init` installs the app (#179), because until then `init` installs the TypeScript node on each machine. The node hears sleep through `NSWorkspace`.
- The node is tested in Swift Testing, in `apps/macos`, through a bun glue step in the root `test` script, because `apps/macos` has no `package.json`. A test of several machines runs whole nodes in one process, and gives each one its tailnet, its secret, the split DNS API, the sleep events, the check that the machine serves `.internal` names, and the clock in memory (`Tests/DevsiteNodeTests/TestMachines.swift`). `NodeProcessTests.swift` alone starts the node as a process, for what only a process shows: a signal, a taken port, and the start after an update.
- The Swift node first reads the Tailscale secret through `/usr/bin/security`, as the TypeScript node did, because the stored item trusts only that program and a direct read would show a prompt with no one present. #180 then gives the item an access list of devsite's Team ID and moves the node to a direct Keychain call, so only devsite's signed app reads the secret with no prompt.
- The Swift setup follows the one in the io app: SwiftFormat (`.swiftformat`) and SwiftLint (`.swiftlint.yml`) through `maintenance/code-style/format-swift.sh`, `lint-swift.sh`, and `analyze-swift.sh`, the tools at pinned versions from `maintenance/tools/install-tools.sh`, and the CI jobs `format-swift` and `lint-swift`. devsite is public, so these jobs run on GitHub's macOS runners.

## Consequences

- The node's file is about 7 MB (a minimal SwiftNIO server measured 7.2 MB and 7.7 MB idle memory), and SwiftNIO is a dependency Renovate keeps up to date.

## Rejected

- **Network.framework alone:** devsite would own an HTTP/1.1 parser (chunked bodies, keep-alive, upgrades), the code every dev server's traffic goes through; SwiftNIO's parser is llhttp, the one Node.js uses.
- **Hummingbird 2:** a web framework on SwiftNIO that adds dependencies and routing the node does not need.
- **A JSON Schema per route:** a third copy of each answer type, which both sides would still need tests to follow.
- **Types generated from one side:** a code generator in the build for about 6 answer types.
