// swift-tools-version: 6.2
// A development tool: fills a catalog and thumbnails for the app. See scripts/seed-dev-library.sh.
import PackageDescription

let package = Package(
    name: "SeedDevLibrary",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "../../Packages/RollKit"),
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
    ],
    targets: [
        .executableTarget(
            name: "SeedDevLibrary",
            dependencies: [
                .product(name: "RollCore", package: "RollKit"),
                .product(name: "RollIngest", package: "RollKit"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
