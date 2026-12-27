// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "UniFiApproval",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "UniFiApproval"),
        .testTarget(name: "UniFiApprovalTests", dependencies: ["UniFiApproval"]),
    ]
)
