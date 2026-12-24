import Foundation
import Testing

@testable import AquaDisplay

struct ItemIndexTests {
    @Test func splitGroupResolvesToItsRemainingRun() {
        var index = ItemIndex()
        index.replaceAll(ids: ["a0", "a1", "a2"], groups: ["a", "a", "a"])
        index.replace(1..<1, ids: ["b0"], groups: ["b"])
        index.replace(0..<1, ids: ["c0"], groups: ["c"])
        #expect(index.ids == ["c0", "b0", "a1", "a2"])
        #expect(index.groupStart(for: "a") == 2)
        #expect(index.groupEnd(from: 2) == 4)
        #expect(index.index(for: "a0") == nil)
    }

    @Test func bulkMidListRemovalWithDuplicateIDsRebuildsExactIndices() {
        var index = ItemIndex()
        let ids = (0..<200).map { "dup-\($0 % 20)" }
        let groups = (0..<200).map { "g-\($0 % 10)" }
        index.replaceAll(ids: ids, groups: groups)
        index.replace(0..<50, ids: [], groups: [])
        #expect(index.count == 150)
        for k in 0..<20 {
            let expected = Array(ids.dropFirst(50)).firstIndex(of: "dup-\(k)")
            #expect(index.index(for: "dup-\(k)") == expected)
        }
    }

    @Test func lazyGroupStartsTransitionsCleanlyToCustomGroups() {
        var index = ItemIndex()
        let ids = (0..<100).map { "item-\($0)" }
        // Start with default groupID == id (lazy groupStarts remains empty).
        index.replaceAll(ids: ids, groups: ids)
        for i in ids.indices {
            #expect(index.groupStart(for: ids[i]) == i)
            #expect(index.groupEnd(from: i) == i + 1)
        }
        // Splice in non-custom items; stays on lazy path.
        index.replace(10..<15, ids: ["x0", "x1"], groups: ["x0", "x1"])
        #expect(index.groupStart(for: "x0") == 10)
        #expect(index.groupStart(for: "item-15") == 12)
        // Transition to custom groups via splice.
        index.replace(12..<14, ids: ["c0", "c1", "c2"], groups: ["grp", "grp", "grp"])
        #expect(index.groupStart(for: "grp") == 12)
        #expect(index.groupEnd(from: 12) == 15)
        #expect(index.groupStart(for: "item-17") == 15)
        // Also test custom-group transition when duplicate IDs exist.
        var dup = ItemIndex()
        dup.replaceAll(ids: ["a", "b", "a"], groups: ["a", "b", "a"])
        #expect(dup.groupStart(for: "a") == 0)
        dup.replace(1..<2, ids: ["x"], groups: ["custom"])
        #expect(dup.groupStart(for: "custom") == 1)
        #expect(dup.groupStart(for: "a") == 0)
    }
}
