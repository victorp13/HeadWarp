// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HeadWarp",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "HeadWarp",
            path: "Sources/HeadWarp"
        ),
        .testTarget(name: "HeadWarpTests", dependencies: ["HeadWarp"])
    ]
)
