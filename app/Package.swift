// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HeavyLock",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "HeavyLock",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/HeavyLock",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
    ]
)
