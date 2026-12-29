// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "GPUMonitor",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "GPUMonitor"),
        .testTarget(name: "GPUMonitorTests", dependencies: ["GPUMonitor"]),
    ]
)
