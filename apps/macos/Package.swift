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
        .executableTarget(name: "devsite", dependencies: ["DevsiteNode", "DevsiteSetup", "DevsiteUpdater"]),
        // Sparkle for the node (ADR 0008), apart from DevsiteNode so its tests link no Sparkle.
        .target(
            name: "DevsiteUpdater",
            dependencies: ["DevsiteNode", .product(name: "Sparkle", package: "Sparkle")],
        ),
        // The machine commands (ADR 0007): the setup, the checks `doctor` runs, `uninstall`, and `ca`.
        .target(
            name: "DevsiteSetup",
            dependencies: ["DevsiteNode"],
            // A link to the npm package's page, as DevsiteNode's offline.html: the "node not running" page Caddy answers.
            resources: [.embedInCode("node-down.html")],
        ),
        .target(
            name: "DevsiteNode",
            dependencies: [
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
            ],
            // A link to the npm package's page, so both nodes serve one file and the binary carries it with no resource bundle.
            resources: [.embedInCode("offline.html")],
        ),
        .testTarget(
            name: "DevsiteNodeTests",
            dependencies: [
                "DevsiteNode",
                // For the stand-in dev server and the browser's connections in the proxy tests.
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
        ),
        // Runs the built devsite program as a process, so the test target depends on it for `swift test` to build it.
        .testTarget(
            name: "DevsiteSetupTests",
            dependencies: [
                "devsite",
                // For the sudo script of the root steps, which a test runs without sudo.
                "DevsiteSetup",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
        ),
    ],
)
