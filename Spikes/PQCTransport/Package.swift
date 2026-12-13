// swift-tools-version: 6.2
// Neptone PQC transport spike. Not part of the app target; see RESULT.md.
import PackageDescription

let package = Package(
    name: "PQCTransportSpike",
    platforms: [.iOS("26.0")],
    products: [
        .library(name: "PQCTransportSpike", targets: ["PQCTransportSpike"]),
    ],
    targets: [
        // Built by `run-spike.sh xcframework` from server/mobile/neptonetls (Go c-archive).
        .binaryTarget(name: "NeptoneTLS", path: "build/NeptoneTLS.xcframework"),
        .target(
            name: "PQCTransportSpike",
            dependencies: ["NeptoneTLS"],
            linkerSettings: [
                .linkedLibrary("resolv"),
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        // Test helper: turns ObjC exceptions (AVAudioFile seek on some files) into values.
        .target(name: "SpikeObjC"),
        .testTarget(
            name: "PQCTransportSpikeTests",
            dependencies: ["PQCTransportSpike", "SpikeObjC"],
            // Test scaffolding uses delegates/KVO polling; keep it out of strict-concurrency noise.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
