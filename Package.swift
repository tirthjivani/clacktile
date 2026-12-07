// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Clacktile",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Clacktile", targets: ["Clacktile"]),
        .executable(name: "clacktile-bench", targets: ["clacktile-bench"]),
    ],
    targets: [
        // Real-time audio core in plain C: lock-free trigger queues + voice mixer.
        // Nothing in here allocates, locks, or touches the Swift/ObjC runtime.
        .target(
            name: "ClacktileDSP",
            path: "Sources/ClacktileDSP",
            cSettings: [.unsafeFlags(["-O3", "-ffast-math", "-fno-exceptions"])]
        ),
        // Everything that is not UI: audio engine, synth, input, packs, settings model,
        // updater, website quiet bridge.
        .target(
            name: "ClacktileCore",
            dependencies: ["ClacktileDSP"],
            path: "Sources/ClacktileCore",
            swiftSettings: [.unsafeFlags(["-Ounchecked"], .when(configuration: .release))],
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Network"),   // Web/WebBridgeServer: loopback listener for the website
            ]
        ),
        // The menu-bar app (AppKit only, no SwiftUI: keeps the resident footprint small).
        .executableTarget(
            name: "Clacktile",
            dependencies: ["ClacktileCore"],
            path: "Sources/Clacktile",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        // Headless self-test + benchmark: latency, render cost, memory stability, preview WAVs.
        .executableTarget(
            name: "clacktile-bench",
            dependencies: ["ClacktileCore", "ClacktileDSP"],
            path: "Sources/clacktile-bench"
        ),
    ]
)
