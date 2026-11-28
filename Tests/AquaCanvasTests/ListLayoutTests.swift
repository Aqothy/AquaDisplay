import CoreGraphics
import Foundation
import Testing
@testable import AquaCanvas

struct ListLayoutTests {
    @Test func parsingMidHistoryStaysOnShiftLog() throws {
        var layout = ListLayout()
        layout.replace(
            ids: (0..<1_000).map { "m\($0)#pending" }, groups: (0..<1_000).map { "m\($0)" }
        ) { _ in 60 }
        for idx in [500, 400, 300] {
            let pos = try #require(layout.index(for: "m\(idx)#pending"))
            layout.replaceItems(
                pos..<(pos + 1), ids: ["m\(idx)#0", "m\(idx)#1"],
                groups: ["m\(idx)", "m\(idx)"], heights: [30, 40])
            #expect(!layout.hasScatteredGroups)
        }
        #expect(layout.pendingEditCount == 3)
    }

    @Test func sameSizeSplicesDoNotAppendToShiftLog() {
        let ids = (0..<200).map { "r\($0)" }
        var layout = ListLayout()
        layout.replace(ids: ids, groups: ids) { _ in 40 }
        for step in 0..<80 {
            layout.replaceItems(100..<101, ids: ["s\(step)"], groups: ["s\(step)"], heights: [42])
        }
        #expect(layout.pendingEditCount == 0)
        #expect(layout.index(for: "s79") == 100)
        #expect(layout.index(for: "r199") == 199)
    }

    @Test(arguments: 0..<8)
    func randomSplicesAndHeightsMatchFreshRebuild(seed: Int) {
        var rng = TestRNG(seed: 0x6E0_5EED &+ UInt64(seed))
        let duplicatePercent = seed.isMultiple(of: 2) ? 0 : 12
        let scatteredGroupPercent = seed.isMultiple(of: 2) ? 2 : 10
        var counter = 0
        var ids: [String] = []
        var groups: [String] = []
        var heights: [CGFloat] = []
        for index in 0..<40 {
            ids.append("r\(index)")
            groups.append("g\(index / 3)")
            heights.append(CGFloat(rng.int(in: 1..<90)))
        }
        var layout = ListLayout()
        layout.replace(ids: ids, groups: groups) { heights[$0] }
        var everIDs = Set(ids)
        var everGroups = Set(groups)

        for step in 0..<300 {
            if rng.chance(20), !ids.isEmpty {
                var updates: [String: CGFloat] = [:]
                for _ in 0..<rng.int(in: 1..<4) {
                    updates[rng.pick(ids)] = CGFloat(rng.int(in: 1..<90))
                }
                layout.setHeights(updates)
                for (id, height) in updates {
                    if let index = ids.firstIndex(of: id) { heights[index] = height }
                }
            } else {
                let start = rng.int(in: 0..<(ids.count + 1))
                let end = start + rng.int(in: 0..<(min(4, ids.count - start) + 1))
                let newCount = rng.int(in: 0..<(ids.count > 120 ? 2 : 5))
                var newIDs: [String] = []
                var newGroups: [String] = []
                var newHeights: [CGFloat] = []
                for _ in 0..<newCount {
                    let id: String
                    if !ids.isEmpty, rng.int(in: 0..<100) < duplicatePercent {
                        id = rng.pick(ids)
                    } else {
                        counter += 1
                        id = "n\(counter)"
                    }
                    let roll = rng.int(in: 0..<100)
                    let group: String
                    if roll < scatteredGroupPercent, !groups.isEmpty {
                        group = rng.pick(groups)
                    } else if roll < 45, start > 0 {
                        group = groups[start - 1]
                    } else if roll < 80, end < groups.count {
                        group = groups[end]
                    } else {
                        counter += 1
                        group = "f\(counter)"
                    }
                    newIDs.append(id)
                    newGroups.append(group)
                    newHeights.append(CGFloat(rng.int(in: 1..<90)))
                }
                layout.replaceItems(start..<end, ids: newIDs, groups: newGroups, heights: newHeights)
                ids.replaceSubrange(start..<end, with: newIDs)
                groups.replaceSubrange(start..<end, with: newGroups)
                heights.replaceSubrange(start..<end, with: newHeights)
                everIDs.formUnion(newIDs)
                everGroups.formUnion(newGroups)
            }
            var rebuilt = ListLayout()
            rebuilt.replace(ids: ids, groups: groups) { heights[$0] }
            #expect(layout.ids == ids, "seed \(seed) step \(step)")
            #expect(layout.totalHeight == rebuilt.totalHeight, "seed \(seed) step \(step)")
            for index in 0...ids.count {
                #expect(layout.offset(at: index) == rebuilt.offset(at: index), "seed \(seed) step \(step) idx \(index)")
            }
            for id in everIDs {
                #expect(layout.index(for: id) == rebuilt.index(for: id), "seed \(seed) step \(step) id \(id)")
            }
            for group in everGroups {
                let saved = CanvasSavedPlace(anchorID: "\u{0}missing", offsetIntoItem: 0, groupID: group, offsetIntoGroup: 7)
                #expect(layout.offset(for: saved) == rebuilt.offset(for: saved), "seed \(seed) step \(step) group \(group)")
            }
        }
    }

    @Test func selectableSpanFenwickTreeMatchesLinearSum() {
        var layout = ListLayout()
        let ids = (0..<50).map { "i\($0)" }
        let spans = (0..<50).map { $0.isMultiple(of: 3) ? 0 : ($0 * 7 + 5) }
        layout.replace(ids: ids, groups: ids, selectableSpans: spans) { _ in 30 }
        #expect(layout.selectableSpan(in: 0..<50) == spans.reduce(0, +))
        #expect(layout.selectableSpan(in: 10..<25) == spans[10..<25].reduce(0, +))
        layout.setSelectableSpan(100, at: 15)
        var updated = spans
        updated[15] = 100
        #expect(layout.selectableSpan(in: 10..<25) == updated[10..<25].reduce(0, +))
    }
}
