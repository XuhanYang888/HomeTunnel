// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "HomeTunnel",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "TunnelCore"),
        .executableTarget(name: "HomeTunnel", dependencies: ["TunnelCore"]),
        .testTarget(name: "TunnelCoreTests", dependencies: ["TunnelCore", "HomeTunnel"])
    ]
)
