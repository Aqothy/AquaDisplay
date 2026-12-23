// swift-tools-version: 6.2
import Foundation
import PackageDescription

// Release benchmarks. AQUA_PATH selects the AquaDisplay copy, for scripts/compare.sh.
let aquaPath = ProcessInfo.processInfo.environment["AQUA_PATH"] ?? "../.."

let package = Package(
    name: "Bench",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "AquaDisplay", path: aquaPath)],
    targets: [
        .executableTarget(
            name: "aqua-bench",
            dependencies: [.product(name: "AquaDisplay", package: "AquaDisplay")],
            swiftSettings: [.unsafeFlags(["-enable-testing"])]
        )
    ]
)
