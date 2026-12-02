// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "RoutingPlane",
    // Only the platforms CI actually builds: macOS (swift build/test) and iOS (xcodebuild).
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "RoutingPlane", targets: ["RoutingPlane"]),
        .library(name: "RoutingPlaneUI", targets: ["RoutingPlaneUI"]),
    ],
    targets: [
        .target(name: "RoutingPlane"),
        .target(name: "RoutingPlaneUI", dependencies: ["RoutingPlane"]),
        .testTarget(name: "RoutingPlaneTests", dependencies: ["RoutingPlane"]),
    ]
)
