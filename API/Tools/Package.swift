// swift-tools-version: 6.0
// Pins the OpenAPI generator used by `API/generate.sh`. Not part of the app build: the
// generated client is checked in, so building Neptone needs no plugin and no network beyond
// resolving the runtime package.
import PackageDescription

let package = Package(
    name: "NeptoneAPITools",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-generator", exact: "1.14.4"),
    ]
)
