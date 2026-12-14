// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HeavyLock",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        // Vendored from the Lilas repository; change it only with sync-lilas-ipc-vendor.sh. Linked by HeavyIPC (heavyd) and HeavyIPCClient (the app).
        .package(path: "Vendor/LilasIPC"),
    ],
    targets: [
        // Sampler, config and snapshot model shared by the app and the headless daemon
        .target(
            name: "HeavyCore",
            path: "Sources/HeavyCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // heavyd's local IPC endpoint (LilasIPC server mounted on <state>/heavyd.sock)
        .target(
            name: "HeavyIPC",
            dependencies: [
                "HeavyCore",
                .product(name: "LilasIPC", package: "LilasIPC"),
                .product(name: "LilasIPCServer", package: "LilasIPC"),
            ],
            path: "Sources/heavyd/IPC"
        ),
        // The app's side of heavyd's IPC: server check, reconnect backoff and the status-to-menu mapping
        .target(
            name: "HeavyIPCClient",
            dependencies: ["HeavyCore", .product(name: "LilasIPC", package: "LilasIPC")],
            path: "Sources/HeavyIPCClient"
        ),
        .executableTarget(
            name: "heavyd",
            dependencies: ["HeavyCore", "HeavyIPC"],
            path: "Sources/heavyd",
            exclude: ["IPC"]
        ),
        .executableTarget(
            name: "HeavyLock",
            dependencies: ["HeavyCore", "HeavyIPCClient", .product(name: "Sparkle", package: "Sparkle")],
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
        .testTarget(
            name: "HeavyIPCClientTests",
            dependencies: ["HeavyIPCClient", "HeavyIPC", "HeavyCore", .product(name: "LilasIPC", package: "LilasIPC")],
            path: "Tests/HeavyIPCClientTests"
        ),
        .testTarget(
            name: "HeavyIPCTests",
            dependencies: ["HeavyIPC", "HeavyCore", .product(name: "LilasIPC", package: "LilasIPC")],
            path: "Tests/HeavyIPCTests"
        ),
    ]
)
