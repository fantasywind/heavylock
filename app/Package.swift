// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HeavyLock",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        // Vendored from the Lilas repository; change it only with sync-lilas-ipc-vendor.sh. Not linked yet.
        .package(path: "Vendor/LilasIPC"),
    ],
    targets: [
        // Sampler, config and snapshot model shared by the app and the headless daemon
        .target(
            name: "HeavyCore",
            path: "Sources/HeavyCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "heavyd",
            dependencies: ["HeavyCore"],
            path: "Sources/heavyd"
        ),
        .executableTarget(
            name: "HeavyLock",
            dependencies: ["HeavyCore", .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/HeavyLock",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        .testTarget(
            name: "HeavyCoreTests",
            dependencies: ["HeavyCore"],
            path: "Tests/HeavyCoreTests"
        ),
    ]
)
