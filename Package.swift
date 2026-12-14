// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PortOS",
    platforms: [.macOS(.v13), .iOS(.v16), .tvOS(.v16), .watchOS(.v9)],
    products: [
        .library(name: "PortOS", targets: ["PortOS"]),
    ],
    targets: [
        .target(name: "PortOS"),
        .testTarget(name: "PortOSTests", dependencies: ["PortOS"]),
    ]
)
