// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LattoCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "LattoCore", targets: ["LattoCore"]),
    ],
    targets: [
        .target(name: "LattoCore"),
        .testTarget(
            name: "LattoCoreTests",
            dependencies: ["LattoCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
