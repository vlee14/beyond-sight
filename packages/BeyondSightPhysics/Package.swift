// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BeyondSightPhysics",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "BeyondSightPhysics",
            targets: ["BeyondSightPhysics"]
        )
    ],
    targets: [
        .target(
            name: "BeyondSightPhysics",
            path: "Sources/BeyondSightPhysics"
        ),
        .testTarget(
            name: "BeyondSightPhysicsTests",
            dependencies: ["BeyondSightPhysics"],
            path: "Tests/BeyondSightPhysicsTests"
        )
    ]
)
