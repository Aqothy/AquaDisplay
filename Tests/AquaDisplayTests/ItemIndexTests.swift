import Foundation
import Testing

@testable import AquaDisplay

struct ItemIndexTests {
    @Test func splitGroupResolvesToItsRemainingRun() {
        var index = ItemIndex()
        index.replace(0..<0, ids: ["a0", "a1", "a2"], groups: ["a", "a", "a"])
        index.replace(1..<1, ids: ["b0"], groups: ["b"])
        index.replace(0..<1, ids: ["c0"], groups: ["c"])
        #expect(index.ids == ["c0", "b0", "a1", "a2"])
        #expect(index.first(ofGroup: "a") == 2)
        #expect(index.group(around: 3) == 2...3)
        #expect(index.index(for: "a0") == nil)
    }

    @Test func bulkMidListRemovalWithDuplicateIDsRebuildsExactIndices() {
        var index = ItemIndex()
        let ids = (0..<200).map { "dup-\($0 % 20)" }
        let groups = (0..<200).map { "g-\($0 % 10)" }
        index.replace(0..<0, ids: ids, groups: groups)
        index.replace(0..<50, ids: [], groups: [])
        #expect(index.count == 150)
        for k in 0..<20 {
            let expected = Array(ids.dropFirst(50)).firstIndex(of: "dup-\(k)")
            #expect(index.index(for: "dup-\(k)") == expected)
        }
    }
}
