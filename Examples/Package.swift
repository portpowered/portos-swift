// swift-tools-version:5.9
// Runnable examples. From this directory: PORTOS_ACCESS_TOKEN=... swift run list-endpoints
import PackageDescription

let package = Package(
    name: "PortOSExamples",
    platforms: [.macOS(.v13), .iOS(.v16)],
    dependencies: [.package(name: "portos-swift", path: "..")],
    targets: [
        .executableTarget(name: "quickstart", dependencies: [.product(name: "PortOS", package: "portos-swift")]),
        .executableTarget(name: "list-endpoints", dependencies: [.product(name: "PortOS", package: "portos-swift")]),
        .executableTarget(name: "control-simulator", dependencies: [.product(name: "PortOS", package: "portos-swift")]),
    ]
)
