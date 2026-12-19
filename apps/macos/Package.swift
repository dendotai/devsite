// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "devsite",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "devsite", targets: ["devsite"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.28.0"),
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.46.1"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: [
        .executableTarget(
            name: "devsite",
            dependencies: ["DevsiteMachine", "DevsiteNode", "DevsiteNodeApi", "DevsiteSetup", "DevsiteUpdater"],
        ),
        // Sparkle for the node (ADR 0008), apart from DevsiteNode so its tests link no Sparkle.
        .target(
            name: "DevsiteUpdater",
            dependencies: ["DevsiteMachine", "DevsiteNode", .product(name: "Sparkle", package: "Sparkle")],
        ),
        // The machine commands (ADR 0007): the setup, the checks `doctor` runs, `uninstall`, and `ca`.
        .target(
            name: "DevsiteSetup",
            dependencies: ["DevsiteCaddy", "DevsiteDaemons", "DevsiteMachine", "DevsiteNodeApi", "DevsiteSteps"],
        ),
        // The facts of this machine for the node and the setup: paths, settings, programs, Homebrew, the firewall, Tailscale, the Keychain.
        .target(name: "DevsiteMachine"),
        // What the node and its clients agree on: the answers, the ports, the headers, the name rule, the version comparison.
        .target(name: "DevsiteNodeApi"),
        // What the machine commands share: a check, a step, the one sudo call, the questions, the diff, the local HTTP calls, and how a command runs and prints.
        .target(name: "DevsiteSteps", dependencies: ["DevsiteMachine"]),
        // Caddy: its install, config, process, and CA root, for the setup and for the node's repair after a Homebrew upgrade.
        .target(
            name: "DevsiteCaddy",
            dependencies: ["DevsiteMachine", "DevsiteNodeApi", "DevsiteSteps"],
            // A link to the npm package's page, as DevsiteNode's offline.html: the "node not running" page Caddy answers.
            resources: [.embedInCode("node-down.html")],
        ),
        // The two root LaunchDaemons, for the setup and for the node's repair after a Homebrew upgrade.
        .target(name: "DevsiteDaemons", dependencies: ["DevsiteMachine", "DevsiteSteps"]),
        // A request sent to a dev server or to another machine: the connections, their reuse, retry, flow control, and time limits.
        .target(
            name: "DevsiteForwarding",
            dependencies: [
                "DevsiteMachine",
                "DevsiteNodeApi",
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
            ],
        ),
        // This machine's projects: the state file, the dev server each name opens, its process, and its start command.
        .target(
            name: "DevsiteProjects",
            dependencies: [
                "DevsiteForwarding",
                "DevsiteMachine",
                "DevsiteNodeApi",
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
        ),
        // The nodes on the other machines: the calls to them, the port each one listens on, and the listeners for their calls.
        .target(
            name: "DevsitePeers",
            dependencies: [
                "DevsiteForwarding",
                "DevsiteMachine",
                "DevsiteNodeApi",
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
        ),
        // The main machine: the heartbeats, the takeover, and the split DNS route.
        .target(
            name: "DevsiteMainMachine",
            dependencies: [
                "DevsiteMachine",
                "DevsiteNodeApi",
                "DevsitePeers",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
        ),
        .target(
            name: "DevsiteNode",
            dependencies: [
                "DevsiteCaddy",
                "DevsiteDaemons",
                "DevsiteForwarding",
                "DevsiteMachine",
                "DevsiteMainMachine",
                "DevsiteNodeApi",
                "DevsitePeers",
                "DevsiteProjects",
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
            // A link to the npm package's page, so both nodes serve one file and the binary carries it with no resource bundle.
            resources: [.embedInCode("offline.html")],
        ),
        .testTarget(name: "DevsiteMachineTests", dependencies: ["DevsiteMachine"]),
        .testTarget(name: "DevsiteNodeApiTests", dependencies: ["DevsiteNodeApi"]),
        // Package.swift and the imports against the module map in CLAUDE.md.
        .testTarget(name: "ModuleMapTests", dependencies: ["DevsiteMachine"]),
        .testTarget(
            name: "DevsiteNodeTests",
            dependencies: [
                // devsite's route as the setup writes it, for the tests that run a real Caddy on it.
                "DevsiteCaddy",
                "DevsiteForwarding",
                "DevsiteMachine",
                "DevsiteMainMachine",
                "DevsiteNode",
                "DevsiteNodeApi",
                "DevsitePeers",
                "DevsiteProjects",
                // The built program, which NodeProcessTests.swift runs.
                "devsite",
                // For the stand-in dev server, the browser's connections, and the stand-in for the other machine's Caddy.
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
                .product(name: "NIOHPACK", package: "swift-nio-http2"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
            ],
        ),
        // Runs the built devsite program as a process, so the test target depends on it for `swift test` to build it.
        .testTarget(
            name: "DevsiteSetupTests",
            dependencies: [
                "devsite",
                "DevsiteCaddy",
                "DevsiteDaemons",
                "DevsiteMachine",
                // For the sudo script of the root steps, which a test runs without sudo.
                "DevsiteSetup",
                "DevsiteSteps",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
        ),
    ],
)
