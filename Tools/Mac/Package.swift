// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Mac",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "AquaDisplay", path: "../..")],
    targets: [
        .executableTarget(
            name: "aqua-mac", dependencies: [.product(name: "AquaDisplay", package: "AquaDisplay")],
            swiftSettings: [.unsafeFlags(["-enable-testing"])])
    ]
)
