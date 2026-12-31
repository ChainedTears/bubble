// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "BubbleKit",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "BubbleKit", targets: ["BubbleKit"])],
    targets: [
        // Error correction runs on every packet and is unusably slow unoptimized.
        .target(name: "BubbleKit", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .testTarget(name: "BubbleKitTests", dependencies: ["BubbleKit"]),
    ]
)
