// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AquaDisplay",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "AquaText", targets: ["AquaText"]),
        .library(name: "AquaDisplay", targets: ["AquaDisplay"]),
    ],
    targets: [
        .target(
            name: "AquaText"
        ),
        .target(
            name: "AquaDisplay",
            dependencies: ["AquaText"]
        ),
        .testTarget(
            name: "AquaTextTests",
            dependencies: ["AquaText"]
        ),
        .testTarget(
            name: "AquaDisplayTests",
            dependencies: ["AquaDisplay", "AquaText"]
        ),
    ]
)
