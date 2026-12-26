// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RollKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "RollCore", targets: ["RollCore"]),
        .library(name: "RollCrypto", targets: ["RollCrypto"]),
        .library(name: "RollIngest", targets: ["RollIngest"]),
        .library(name: "RollSync", targets: ["RollSync"]),
        .library(name: "RollEngine", targets: ["RollEngine"]),
        // The XPC names, code signing rules and Finder protocol: Foundation and Security only (the Finder extension).
        .library(name: "RollXPCShared", targets: ["RollXPCShared"]),
        // The AI edits: the image model and the merge into the photo. Only the app uses it.
        .library(name: "RollAI", targets: ["RollAI"]),
        // The rules for the password of a link: the app checks one while the user types it.
        .library(name: "RollShare", targets: ["RollShare"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
        .package(url: "https://github.com/orlandos-nl/Citadel", from: "0.12.0"),
        .package(url: "https://github.com/soto-project/soto", from: "7.0.0"),
        // Transitive packages that RollKit also imports directly. The requirements match the ones
        // Citadel and Soto declare, so they add no new package and change no pinned version.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.100.0"),
        .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", "0.3.4"..<"0.4.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
    ],
    targets: [
        // Every target lists every module it imports, so no build depends on a module that only
        // arrives through another target's dependencies.
        .target(
            name: "RollCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]
        ),
        .target(name: "RollCrypto"),
        .target(name: "RollIngest", dependencies: ["RollCore"]),
        .target(
            name: "RollSync",
            dependencies: [
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "SotoS3", package: "soto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
            ]
        ),
        .target(name: "RollXPCShared"),
        // RollCrypto: one owner of the process-wide switch for keychain dialogs.
        .target(name: "RollAI", dependencies: ["RollCrypto"]),
        // The share format and the web page of a shared album: Foundation, CryptoKit and CommonCrypto only. The page is
        // compiled into the code, because the helper is a bare tool and has no resource bundle beside it.
        .target(
            name: "RollShare",
            resources: ["index.html", "share.css", "share.js", "files.js", "format.js", "viewer.js", "words.js"].map {
                .embedInCode("Resources/\($0)")
            }
        ),
        .target(
            name: "RollEngine",
            dependencies: [
                "RollCore", "RollCrypto", "RollIngest", "RollShare", "RollSync", "RollXPCShared",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "RollCoreTests",
            dependencies: ["RollCore", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .testTarget(name: "RollCryptoTests", dependencies: ["RollCrypto"]),
        .testTarget(name: "RollIngestTests", dependencies: ["RollIngest", "RollCore"]),
        .testTarget(name: "RollAITests", dependencies: ["RollAI", "RollCore", "RollIngest"]),
        .testTarget(
            name: "RollSyncTests",
            dependencies: [
                "RollSync",
                .product(name: "SotoS3", package: "soto"),
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
            ]
        ),
        // web-tests holds the browser tests of the page (npm, development only).
        .testTarget(name: "RollShareTests", dependencies: ["RollShare"], exclude: ["web-tests", "share-vectors.json"]),
        .testTarget(
            name: "RollEngineTests",
            dependencies: [
                "RollEngine", "RollCore", "RollCrypto", "RollIngest", "RollShare", "RollSync", "RollXPCShared",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
