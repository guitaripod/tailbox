// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Tailbox",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "TailboxCore", targets: ["TailboxCore"]),
        .library(name: "TailboxClient", targets: ["TailboxClient"]),
        .executable(name: "tailboxd", targets: ["tailboxd"]),
        .executable(name: "tailbox", targets: ["tailbox"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.25.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.35.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.15.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.90.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.3.0"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(
            name: "TailboxCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .target(
            name: "TailboxServer",
            dependencies: [
                "TailboxCore",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .target(
            name: "TailboxClient",
            dependencies: [
                "TailboxCore",
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .executableTarget(
            name: "tailboxd",
            dependencies: [
                "TailboxServer",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "tailbox",
            dependencies: [
                "TailboxClient",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(name: "TailboxCoreTests", dependencies: ["TailboxCore"]),
        .testTarget(
            name: "TailboxServerTests",
            dependencies: [
                "TailboxServer",
                "TailboxClient",
                .product(name: "HummingbirdTesting", package: "hummingbird"),
            ]
        ),
    ]
)
