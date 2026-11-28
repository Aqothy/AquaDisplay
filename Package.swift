// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AquaCanvas",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "AquaCanvas", targets: ["AquaCanvas"]),
    ],
    targets: [
        .target(
            name: "AquaCanvas"
        ),
        .testTarget(
            name: "AquaCanvasTests",
            dependencies: ["AquaCanvas"]
        ),
    ]
)
