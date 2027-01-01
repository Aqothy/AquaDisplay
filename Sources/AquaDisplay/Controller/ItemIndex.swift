import Foundation

/// Where each item is in the list, by its ID. Reading all IDs again takes 4 ms for 100,000 items, too long for each
/// placeholder that expands during a scroll. So an edit within the list is noted, and a lookup follows the notes.
struct ItemIndex: Sendable {
    static let maxNotedEdits = 128

    private struct Edit: Sendable { let start, removed, added: Int }
    /// Where an item was when `edits` had `editCount` edits.
    private struct Place: Sendable { let index, editCount: Int }

    private(set) var ids: [String] = []
    private var groups: [String] = []
    private var places: [String: Place] = [:]
    private var edits: [Edit] = []

    var count: Int { ids.count }

    func index(for id: String) -> Int? {
        guard let place = places[id] else { return nil }
        return edits[place.editCount...].reduce(place.index) { index, edit in
            index < edit.start ? index : index + edit.added - edit.removed
        }
    }

    func groupID(at index: Int) -> String { groups[index] }
    mutating func setGroup(_ group: String, at index: Int) { groups[index] = group }

    /// The items around `index` with the same group.
    func group(around index: Int) -> ClosedRange<Int> {
        var (first, last) = (index, index)
        while first > 0, groups[first - 1] == groups[index] { first -= 1 }
        while last + 1 < count, groups[last + 1] == groups[index] { last += 1 }
        return first...last
    }

    /// This looks through the whole list.
    func first(ofGroup group: String) -> Int? { groups.firstIndex(of: group) }

    mutating func replace(_ range: Range<Int>, ids newIDs: [String], groups newGroups: [String]) {
        let (old, isEnd) = (Array(ids[range]), range.upperBound == count)
        ids.replaceSubrange(range, with: newIDs)
        groups.replaceSubrange(range, with: newGroups)
        guard old != newIDs else { return }
        // An ID that is used twice is a mistake of the app. The first item with it is found.
        guard places.count == count - newIDs.count + old.count, edits.count < Self.maxNotedEdits else { return readAll() }
        for id in old { places[id] = nil }
        if !isEnd, old.count != newIDs.count { edits.append(Edit(start: range.lowerBound, removed: old.count, added: newIDs.count)) }
        for (offset, id) in newIDs.enumerated() {
            let place = Place(index: range.lowerBound + offset, editCount: edits.count)
            guard places.updateValue(place, forKey: id) == nil else { return readAll() }
        }
    }

    private mutating func readAll() {
        edits = []
        places = Dictionary(zip(ids, ids.indices.lazy.map { Place(index: $0, editCount: 0) }), uniquingKeysWith: { first, _ in first })
    }
}
