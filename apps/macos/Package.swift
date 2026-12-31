// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "BubbleHost",
    platforms: [.macOS(.v26)],
    dependencies: [.package(path: "../../BubbleKit")],
    targets: [
        .target(name: "VirtualDisplay", linkerSettings: [.linkedFramework("CoreGraphics")]),
        .executableTarget(name: "BubbleHost", dependencies: ["BubbleKit", "VirtualDisplay"]),
        .executableTarget(name: "TryHost", dependencies: ["BubbleKit"]),
    ]
)
