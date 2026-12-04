// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CDKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CDKit", targets: ["CDKit"]),
        .library(name: "PlaybackSourceABI", targets: ["PlaybackSourceABI"]),
        .executable(name: "AudioCheck", targets: ["AudioCheckCommand"]),
        .executable(name: "HDCDCheck", targets: ["HDCDCheck"]),
        .executable(name: "OpticalCheck", targets: ["OpticalCheck"])
    ],
    targets: [
        .target(name: "HDCD", path: "Sources/HDCD", publicHeadersPath: "include"),
        .target(name: "PlaybackSourceABI", publicHeadersPath: "include"),
        // The app loads this provider from Contents/PlugIns; only tests and check tools link it.
        .target(name: "CDAudioProvider", dependencies: ["PlaybackSourceABI"], publicHeadersPath: "include"),
        .executableTarget(name: "HDCDCheck", dependencies: ["HDCD"]),
        .target(
            name: "CDAudioCore",
            dependencies: ["HDCD"],
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .target(
            name: "CDKit",
            dependencies: ["CDAudioCore", "PlaybackSourceABI"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        // Keep the CLI entry point out of test binaries to avoid async-main symbol collisions.
        .target(name: "AudioCheck", dependencies: ["CDKit", "CDAudioCore", "CDAudioProvider"]),
        .executableTarget(name: "AudioCheckCommand", dependencies: ["AudioCheck"]),
        .executableTarget(name: "OpticalCheck", dependencies: ["CDKit"]),
        .target(
            name: "CDAudioCoreTestSupport",
            dependencies: ["CDAudioCore"],
            path: "Tests/CDAudioCoreTestSupport"
        ),
        .testTarget(
            name: "CDKitTests",
            dependencies: [
                "CDKit", "CDAudioCore", "CDAudioCoreTestSupport",
                "PlaybackSourceABI", "CDAudioProvider"
            ]
        ),
        .testTarget(name: "AudioCheckTests", dependencies: ["AudioCheck"])
    ],
    cLanguageStandard: .c11
)
