import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay

struct ListLayoutTests {
    @Test(arguments: 0..<8)
    func randomSplicesAndResizesMatchFreshRebuild(seed: Int) {
        var rng = TestRNG(seed: 0x6E0_5EED &+ UInt64(seed))
        func size(_ height: CGFloat) -> CGSize { CGSize(width: 400, height: height) }
        var heights = (0..<40).map { _ in CGFloat(rng.int(in: 1..<90)) }
        var layout = ListLayout()
        layout.setViewportWidth(400)
        layout.replaceSizes(in: 0..<0, with: heights.map(size))

        for step in 0..<300 {
            let roll = rng.int(in: 0..<100)
            if roll < 20, !heights.isEmpty {
                var updates: [(index: Int, size: CGSize)] = []
                for _ in 0..<rng.int(in: 1..<4) {
                    let index = rng.int(in: 0..<heights.count)
                    heights[index] = CGFloat(rng.int(in: 1..<90))
                    updates.append((index, size(heights[index])))
                }
                layout.setSizes(updates)
            } else if roll < 25 {
                layout.replaceSizes(in: 0..<layout.count, with: heights.map(size))
            } else {
                let start = rng.int(in: 0..<(heights.count + 1))
                let end = start + rng.int(in: 0..<(min(4, heights.count - start) + 1))
                let added = (0..<rng.int(in: 0..<(heights.count > 120 ? 2 : 5))).map { _ in
                    CGFloat(rng.int(in: 1..<90))
                }
                layout.replaceSizes(in: start..<end, with: added.map(size))
                heights.replaceSubrange(start..<end, with: added)
            }

            var rebuilt = ListLayout()
            rebuilt.setViewportWidth(400)
            rebuilt.replaceSizes(in: 0..<0, with: heights.map(size))
            #expect(layout.count == heights.count, "seed \(seed) step \(step)")
            #expect(layout.contentSize == rebuilt.contentSize, "seed \(seed) step \(step)")
            let frames = heights.indices.map { layout.frame(forItemAt: $0) }
            #expect(frames == heights.indices.map { rebuilt.frame(forItemAt: $0) }, "seed \(seed) step \(step)")

            let y = CGFloat(rng.int(in: -20..<(Int(layout.contentSize.height) + 20)))
            let rect = CGRect(x: 0, y: y, width: 400, height: CGFloat(rng.int(in: 1..<200)))
            #expect(
                layout.indices(overlapping: rect) == frames.indices.filter { frames[$0].intersects(rect) },
                "seed \(seed) step \(step) rect \(rect)")
            let point = CGPoint(x: 200, y: y)
            #expect(
                layout.index(at: point) == frames.indices.first { frames[$0].contains(point) },
                "seed \(seed) step \(step) y \(y)")
        }
    }

    @Test func centersConstrainedColumnAndOnlyInvalidatesWhenItsWidthChanges() {
        var layout = ListLayout(maxWidth: 600, horizontalPadding: 16)
        layout.setViewportWidth(1_000)
        #expect(layout.columnWidth == 600)
        #expect(layout.columnX == 200)
        #expect(!layout.invalidatesItemSizes(whenViewportWidthChangesFrom: 1_000, to: 1_200))
        #expect(layout.invalidatesItemSizes(whenViewportWidthChangesFrom: 1_000, to: 500))
    }
}
