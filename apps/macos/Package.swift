// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "devsite",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "devsite", targets: ["devsite"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.105.3"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.28.0"),
    ],
    targets: [
        .executableTarget(name: "devsite", dependencies: ["DevsiteNode"]),
        .target(
            name: "DevsiteNode",
            dependencies: [
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
            ],
            // A link to the npm package's page, so both nodes serve one file and the binary carries it with no resource bundle.
            resources: [.embedInCode("offline.html")],
        ),
        .testTarget(name: "DevsiteNodeTests", dependencies: ["DevsiteNode"]),
    ],
)
