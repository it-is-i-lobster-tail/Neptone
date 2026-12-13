// swift-tools-version: 6.2
// Option (b) probe: swift-nio-ssl (vendored BoringSSL) speaking the NeptoneD profile.
import PackageDescription

let package = Package(
    name: "NIOProbe",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.38.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.90.0"),
    ],
    targets: [
        .testTarget(
            name: "NIOProbeTests",
            dependencies: [
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
