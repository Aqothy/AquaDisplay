import Foundation
import Testing

@testable import AquaDisplay

struct ItemIndexTests {
    @Test(arguments: 0..<8)
    func randomSplicesMatchFreshRebuild(seed: Int) {
        var rng = TestRNG(seed: 0x6E0_5EED &+ UInt64(seed))
        let duplicatePercent = seed.isMultiple(of: 2) ? 0 : 12
        let scatteredGroupPercent = seed.isMultiple(of: 2) ? 2 : 10
        var counter = 0
        var ids = (0..<40).map { "r\($0)" }
        var groups = (0..<40).map { "g\($0 / 3)" }
        var spans = (0..<40).map { _ in rng.chance(30) ? 0 : rng.int(in: 1..<50) }
        var index = ItemIndex()
        index.replaceAll(ids: ids, groups: groups, spans: spans)
        var everIDs = Set(ids)
        var everGroups = Set(groups)

        for step in 0..<300 {
            if rng.chance(15), !ids.isEmpty {
                let at = rng.int(in: 0..<ids.count)
                spans[at] = rng.int(in: 0..<50)
                index.setSelectableSpan(spans[at], at: at)
            } else {
                let start = rng.int(in: 0..<(ids.count + 1))
                let end = start + rng.int(in: 0..<(min(4, ids.count - start) + 1))
                var newIDs: [String] = []
                var newGroups: [String] = []
                for _ in 0..<rng.int(in: 0..<(ids.count > 120 ? 2 : 5)) {
                    if !ids.isEmpty, rng.int(in: 0..<100) < duplicatePercent {
                        newIDs.append(rng.pick(ids))
                    } else {
                        counter += 1
                        newIDs.append("n\(counter)")
                    }
                    let roll = rng.int(in: 0..<100)
                    if roll < scatteredGroupPercent, !groups.isEmpty {
                        newGroups.append(rng.pick(groups))
                    } else if roll < 45, start > 0 {
                        newGroups.append(groups[start - 1])
                    } else if roll < 80, end < groups.count {
                        newGroups.append(groups[end])
                    } else {
                        counter += 1
                        newGroups.append("f\(counter)")
                    }
                }
                let newSpans = newIDs.map { _ in rng.chance(30) ? 0 : rng.int(in: 1..<50) }
                index.replace(start..<end, ids: newIDs, groups: newGroups, spans: newSpans)
                ids.replaceSubrange(start..<end, with: newIDs)
                groups.replaceSubrange(start..<end, with: newGroups)
                spans.replaceSubrange(start..<end, with: newSpans)
                everIDs.formUnion(newIDs)
                everGroups.formUnion(newGroups)
            }

            var rebuilt = ItemIndex()
            rebuilt.replaceAll(ids: ids, groups: groups, spans: spans)
            #expect(index.ids == ids, "seed \(seed) step \(step)")
            for id in everIDs {
                #expect(index.index(for: id) == rebuilt.index(for: id), "seed \(seed) step \(step) id \(id)")
            }
            for group in everGroups {
                #expect(
                    index.groupStart(for: group) == rebuilt.groupStart(for: group),
                    "seed \(seed) step \(step) group \(group)")
            }
            let lower = rng.int(in: 0..<(ids.count + 1))
            let upper = rng.int(in: lower..<(ids.count + 1))
            #expect(
                index.selectableSpan(in: lower..<upper) == spans[lower..<upper].reduce(0, +),
                "seed \(seed) step \(step)")
            #expect(ids.indices.allSatisfy { index.isSelectable(at: $0) == (spans[$0] > 0) })
        }
    }

    @Test func splitGroupResolvesToItsRemainingRun() {
        var index = ItemIndex()
        index.replaceAll(ids: ["a0", "a1", "a2"], groups: ["a", "a", "a"], spans: [0, 0, 0])
        index.replace(1..<1, ids: ["b0"], groups: ["b"], spans: [0])
        index.replace(0..<1, ids: ["c0"], groups: ["c"], spans: [0])
        #expect(index.ids == ["c0", "b0", "a1", "a2"])
        #expect(index.groupStart(for: "a") == 2)
        #expect(index.groupEnd(from: 2) == 4)
        #expect(index.index(for: "a0") == nil)
    }

    @Test func bulkMidListRemovalWithDuplicateIDsRebuildsExactIndices() {
        var index = ItemIndex()
        let ids = (0..<200).map { "dup-\($0 % 20)" }
        let groups = (0..<200).map { "g-\($0 % 10)" }
        let spans = (0..<200).map { $0.isMultiple(of: 2) ? 10 : 0 }
        index.replaceAll(ids: ids, groups: groups, spans: spans)
        index.replace(0..<50, ids: [], groups: [], spans: [])
        #expect(index.count == 150)
        for k in 0..<20 {
            let expected = Array(ids.dropFirst(50)).firstIndex(of: "dup-\(k)")
            #expect(index.index(for: "dup-\(k)") == expected)
        }
    }

    @Test func lazyGroupStartsTransitionsCleanlyToCustomGroups() {
        var index = ItemIndex()
        let ids = (0..<100).map { "item-\($0)" }
        let spans = Array(repeating: 10, count: 100)
        // Start with default groupID == id (lazy groupStarts remains empty).
        index.replaceAll(ids: ids, groups: ids, spans: spans)
        for i in ids.indices {
            #expect(index.groupStart(for: ids[i]) == i)
            #expect(index.groupEnd(from: i) == i + 1)
        }
        // Splice in non-custom items; stays on lazy path.
        index.replace(10..<15, ids: ["x0", "x1"], groups: ["x0", "x1"], spans: [5, 5])
        #expect(index.groupStart(for: "x0") == 10)
        #expect(index.groupStart(for: "item-15") == 12)
        // Transition to custom groups via splice.
        index.replace(12..<14, ids: ["c0", "c1", "c2"], groups: ["grp", "grp", "grp"], spans: [5, 5, 5])
        #expect(index.groupStart(for: "grp") == 12)
        #expect(index.groupEnd(from: 12) == 15)
        #expect(index.groupStart(for: "item-17") == 15)
        // Also test custom-group transition when duplicate IDs exist.
        var dup = ItemIndex()
        dup.replaceAll(ids: ["a", "b", "a"], groups: ["a", "b", "a"], spans: [1, 1, 1])
        #expect(dup.groupStart(for: "a") == 0)
        dup.replace(1..<2, ids: ["x"], groups: ["custom"], spans: [1])
        #expect(dup.groupStart(for: "custom") == 1)
        #expect(dup.groupStart(for: "a") == 0)
    }
}
