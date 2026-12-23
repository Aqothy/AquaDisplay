// swift-tools-version: 6.2
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

// Some checks optimize the library, as it ships, but keep its assertions. The tests themselves compile
// twice as fast when they are not optimized.
let librarySettings =
    swiftSettings
    + (Context.environment["AQUADISPLAY_OPTIMIZED"] == nil
        ? [] : [.unsafeFlags(["-O", "-assert-config", "Debug"])])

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
            swiftSettings: librarySettings
        ),
        .target(
            name: "AquaDisplay",
            dependencies: ["AquaText"],
            swiftSettings: librarySettings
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
