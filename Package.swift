// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TokenMonitor",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "TokenMonitor", path: "Sources/TokenMonitor"),
        .testTarget(name: "TokenMonitorTests", dependencies: ["TokenMonitor"], path: "Tests/TokenMonitorTests"),
    ],
    swiftLanguageModes: [.v5]
)
