// swift-tools-version: 6.2
import Foundation
import PackageDescription

// Release microbenchmarks. AQUA_PATH selects the AquaDisplay copy; build each copy into its own
// scratch path and compare: scripts/compare.sh.
let aquaPath = ProcessInfo.processInfo.environment["AQUA_PATH"] ?? "../.."

// The finding 13 fix merged the two direction scans into one; the digest records each build's.
let engineSource = try? String(
    contentsOfFile: "\(aquaPath)/Sources/AquaText/TextLayoutEngine.swift", encoding: .utf8)
let scanDefines: [SwiftSetting] =
    engineSource?.contains("bidiParagraphIsRTL") == true ? [.define("TWO_DIRECTION_SCANS")] : []

let package = Package(
    name: "Bench",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "AquaDisplay", path: aquaPath)],
    targets: [
        .executableTarget(
            name: "aqua-bench",
            dependencies: [.product(name: "AquaDisplay", package: "AquaDisplay")],
            swiftSettings: [.unsafeFlags(["-enable-testing"])] + scanDefines
        )
    ]
)
