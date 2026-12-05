// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Keyclack",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Keyclack", targets: ["Keyclack"]),
        .executable(name: "keyclack-bench", targets: ["keyclack-bench"]),
    ],
    targets: [
        // Real-time audio core in plain C: lock-free trigger queues + voice mixer.
        // Nothing in here allocates, locks, or touches the Swift/ObjC runtime.
        .target(
            name: "KeyclackDSP",
            path: "Sources/KeyclackDSP",
            cSettings: [.unsafeFlags(["-O3", "-ffast-math", "-fno-exceptions"])]
        ),
        // Everything that is not UI: audio engine, synth, input, packs, settings model.
        .target(
            name: "KeyclackCore",
            dependencies: ["KeyclackDSP"],
            path: "Sources/KeyclackCore",
            swiftSettings: [.unsafeFlags(["-Ounchecked"], .when(configuration: .release))],
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
            ]
        ),
        // The menu-bar app (AppKit only, no SwiftUI: keeps the resident footprint small).
        .executableTarget(
            name: "Keyclack",
            dependencies: ["KeyclackCore"],
            path: "Sources/Keyclack",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        // Headless self-test + benchmark: latency, render cost, memory stability, preview WAVs.
        .executableTarget(
            name: "keyclack-bench",
            dependencies: ["KeyclackCore", "KeyclackDSP"],
            path: "Sources/keyclack-bench"
        ),
    ]
)
