import CoreGraphics
import CoreVideo
import Foundation

@testable import AquaDisplay
@testable import AquaText

/// Every standard-library or system replacement made in the quality review, checked against the
/// expression it replaced: over the whole input domain where it is finite, otherwise over a dense
/// sweep. Each pair is then timed in this one binary, so both forms get the same optimizer.
@MainActor func runEquivalence() {
    var failures = 0
    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : ": \(detail)")")
        if !ok { failures += 1 }
    }

    // UTF-16 surrogates: LineFitter's context and window ends, the attributed-string run splitter.
    var leadMismatch = 0
    var trailMismatch = 0
    for unit in UInt16.min...UInt16.max {
        if (0xD800...0xDBFF).contains(unit) != UTF16.isLeadSurrogate(unit) { leadMismatch += 1 }
        if (0xDC00...0xDFFF).contains(unit) != UTF16.isTrailSurrogate(unit) { trailMismatch += 1 }
    }
    check("UTF16.isLeadSurrogate == (0xD800...0xDBFF).contains, all 65536 units", leadMismatch == 0)
    check("UTF16.isTrailSurrogate == (0xDC00...0xDFFF).contains, all 65536 units", trailMismatch == 0)

    // UTF-8 continuation bytes: TextDiff's backing up to a scalar start.
    let continuationMismatch = (UInt8.min...UInt8.max).filter { ($0 & 0xC0 == 0x80) != UTF8.isContinuation($0) }
    check("UTF8.isContinuation == (b & 0xC0 == 0x80), all 256 bytes", continuationMismatch.isEmpty)

    // Raster pixel format.
    check("kCVPixelFormatType_32BGRA == 0x4247_5241 ('BGRA')", kCVPixelFormatType_32BGRA == 0x4247_5241)

    // End-jump progress: Duration division against the seconds + attoseconds arithmetic.
    let total = Duration.milliseconds(300)
    var maxDelta = 0.0
    var maxPixelDelta: CGFloat = 0
    var rng = SplitMix64(seed: 7)
    for step in 0..<2_000_000 {
        // Dense from 0 to 0.45 s, at nanosecond granularity with random attoseconds on top.
        let nanos = Int64(step) * 225 + Int64(rng.next() % 225)
        let elapsed = Duration.nanoseconds(nanos) + .init(secondsComponent: 0, attosecondsComponent: Int64(rng.next() % 1_000_000_000))
        let c = elapsed.components
        let old = min(1, (Double(c.seconds) + Double(c.attoseconds) / 1e18) / 0.3)
        let new = min(1, elapsed / total)
        maxDelta = max(maxDelta, abs(old - new))
        // What the progress moves: a jump of up to 100,000 pt on a 3x display.
        let distance: CGFloat = 100_000
        let oldTop = (distance * pow(1 - old, 3) * 3).rounded() / 3
        let newTop = (distance * pow(1 - new, 3) * 3).rounded() / 3
        maxPixelDelta = max(maxPixelDelta, abs(oldTop - newTop))
    }
    check(
        "end-jump progress: Duration / Duration vs seconds+attoseconds, 2M durations", maxDelta < 1e-12,
        "max |Δprogress| = \(maxDelta), max Δ on-screen top over a 100,000 pt jump at 3x = \(maxPixelDelta) pt")

    // Overlay pool: the default subscript against copy, append and store back.
    var oldPool: [String: [Int]] = [:]
    var newPool: [String: [Int]] = [:]
    for n in 0..<10_000 {
        let id = "r\(rng.next() % 5)"
        var bucket = oldPool[id] ?? []
        if bucket.count < 16 {
            bucket.append(n)
            oldPool[id] = bucket
        }
        if newPool[id, default: []].count < 16 { newPool[id, default: []].append(n) }
    }
    check("overlay pool: default-subscript append == copy/append/store", oldPool == newPool)

    // Font default and run style defaults.
    check("TextFont.system() == .system(size: 15)", TextFont.system() == .system(size: 15))
    let style = TextRunStyle()
    check(
        "TextRunStyle defaults == the background radius and insets the converter passed (4, 3x1)",
        style.backgroundCornerRadius == 4 && style.backgroundInsets == TextEdgeInsets(horizontal: 3, vertical: 1))
    check(
        "default concurrency (shared with RasterQueue) == RasterQueue's former max(2, min(4, cores - 2))",
        DisplayConfiguration().concurrency == max(2, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)))

    // concurrentMap: in-place initialization against the former fill-then-overwrite.
    for n in [0, 1, 2, 3, 17, 1000] {
        let input = (0..<n).map { "item \($0)" }
        check("concurrentMap n=\(n) == map", concurrentMap(input) { $0.utf8.count &* 31 } == input.map { $0.utf8.count &* 31 })
    }

    // Timing, same binary. Inputs are opaque to the optimizer (sink and varied data).
    let units = (0..<1_000_000).map { _ in UInt16(truncatingIfNeeded: rng.next()) }
    let bytes = (0..<1_000_000).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
    var sink = 0
    measure("surrogate check, range.contains (1M units)", iterations: 20) {
        for u in units where (0xD800...0xDBFF).contains(u) || (0xDC00...0xDFFF).contains(u) { sink &+= 1 }
    }
    measure("surrogate check, UTF16.is*Surrogate (1M units)", iterations: 20) {
        for u in units where UTF16.isLeadSurrogate(u) || UTF16.isTrailSurrogate(u) { sink &+= 1 }
    }
    measure("continuation check, mask (1M bytes)", iterations: 20) {
        for b in bytes where b & 0xC0 == 0x80 { sink &+= 1 }
    }
    measure("continuation check, UTF8.isContinuation (1M bytes)", iterations: 20) {
        for b in bytes where UTF8.isContinuation(b) { sink &+= 1 }
    }
    let durations = (0..<10_000).map { _ in Duration.nanoseconds(Int64(rng.next() % 400_000_000)) }
    measure("end-jump progress, components (10k)", iterations: 50) {
        for d in durations {
            let c = d.components
            sink &+= Int(min(1, (Double(c.seconds) + Double(c.attoseconds) / 1e18) / 0.3) * 1000)
        }
    }
    measure("end-jump progress, Duration / Duration (10k)", iterations: 50) {
        for d in durations { sink &+= Int(min(1, d / total) * 1000) }
    }
    let ids = (0..<10_000).map { "r\($0 % 7)" }
    measure("pool, copy/append/store (10k, capped 16)", iterations: 50) {
        var pool: [String: [Int]] = [:]
        for (n, id) in ids.enumerated() {
            var bucket = pool[id] ?? []
            if bucket.count < 16 {
                bucket.append(n)
                pool[id] = bucket
            }
        }
        sink &+= pool.count
    }
    measure("pool, default subscript (10k, capped 16)", iterations: 50) {
        var pool: [String: [Int]] = [:]
        for (n, id) in ids.enumerated() where pool[id, default: []].count < 16 { pool[id, default: []].append(n) }
        sink &+= pool.count
    }
    if sink == 42 { print(sink) }
    print(failures == 0 ? "equivalence: all checks pass" : "equivalence: \(failures) FAILED")
}

struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
