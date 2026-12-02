// swift-tools-version:5.9
import PackageDescription

// Only dependencies Nessie.app already ships: GRDB (local SQLite), swift-nio (local server), swift-crypto (token hashing)
let package = Package(
    name: "agent-guard",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "6.29.0"),
        .package(url: "https://github.com/apple/swift-nio", from: "2.60.0"),
        .package(url: "https://github.com/apple/swift-crypto", from: "3.0.0"),
    ],
    targets: [
        .target(name: "LinuxSQLiteShim"),
        .target(name: "GuardCore", dependencies: [
            .product(name: "GRDB", package: "GRDB.swift"),
            .target(name: "LinuxSQLiteShim", condition: .when(platforms: [.linux])),
            .product(name: "Crypto", package: "swift-crypto"),
        ]),
        .executableTarget(name: "nessie-guard", dependencies: [
            "GuardCore",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
        ]),
        .executableTarget(name: "nessie-demo", dependencies: []),
    ]
)
