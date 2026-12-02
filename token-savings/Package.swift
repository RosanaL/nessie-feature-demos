// swift-tools-version:5.9
import PackageDescription

// Again only a dependency Nessie already ships: GRDB for the derived tables.
let package = Package(
    name: "token-savings",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "6.29.0"),
    ],
    targets: [
        .target(name: "LinuxSQLiteShim"),
        .target(name: "SavingsCore", dependencies: [
            .product(name: "GRDB", package: "GRDB.swift"),
            .target(name: "LinuxSQLiteShim", condition: .when(platforms: [.linux])),
        ]),
        .executableTarget(name: "tokensaver", dependencies: ["SavingsCore"]),
    ]
)
