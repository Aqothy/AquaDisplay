// swift-tools-version: 6.2
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "AquaDisplay",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "AquaText", targets: ["AquaText"]),
        .library(name: "AquaDisplay", targets: ["AquaDisplay"]),
    ],
    targets: [
        .target(
            name: "AquaText",
            swiftSettings: swiftSettings
        ),
        .target(
            name: "AquaDisplay",
            dependencies: ["AquaText"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "AquaTextTests",
            dependencies: ["AquaText"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "AquaDisplayTests",
            dependencies: ["AquaDisplay", "AquaText"],
            swiftSettings: swiftSettings
        ),
    ]
)
