import AquaText
import Foundation

struct DisplayFindMatch: Sendable {
    let itemID: String
    /// The item in the list, which is a placeholder until the reader gets near it.
    let listItemID: String
    /// UTF-16 offsets in the item's own text.
    let range: Range<Int>
}

/// The text of an item in the list, and where the matches are in it.
struct FindItem: Sendable {
    struct Part: Sendable {
        let id: String
        let text: DisplayController.ReadText
        var ranges: [Range<Int>] = []
    }

    let id: String
    /// One, or those that a placeholder expands into.
    var parts: [Part] = []
    /// Whether `parts` are of what the item has now, so that the next letter that is typed needn't read it again.
    var isRead = false
}

/// The matches in the order of the list.
struct FindMatches: RandomAccessCollection, Sendable {
    private(set) var items: [FindItem] = []
    /// How many matches there are up to the end of each item.
    private var ends: [Int] = []

    var startIndex: Int { 0 }
    var endIndex: Int { ends.last ?? 0 }

    subscript(position: Int) -> DisplayFindMatch {
        let index = ends.indices.partitionPoint { ends[$0] > position }
        var place = position - start(ofItemAt: index)
        let item = items[index]
        let part = item.parts.first {
            if place < $0.ranges.count { return true }
            place -= $0.ranges.count
            return false
        }
        guard let part else { preconditionFailure("No match at \(position)") }
        return DisplayFindMatch(itemID: part.id, listItemID: item.id, range: part.ranges[place])
    }

    func start(ofItemAt index: Int) -> Int { index == 0 ? 0 : ends[index - 1] }

    /// The first from `match` on, which was in the item at `index`.
    func position(from match: DisplayFindMatch, inItemAt index: Int) -> Int {
        var start = start(ofItemAt: index)
        for part in items[index].parts {
            if part.id == match.itemID {
                return start + part.ranges.indices.partitionPoint { part.ranges[$0].lowerBound >= match.range.lowerBound }
            }
            start += part.ranges.count
        }
        return start
    }

    /// `change` leaves the items before `index` as they are.
    mutating func update(from index: Int, _ change: (inout [FindItem]) -> Void) {
        change(&items)
        ends.removeSubrange(index...)
        for item in items[index...] { ends.append(item.parts.reduce(endIndex) { $0 + $1.ranges.count }) }
    }
}

struct TextSearch: Sendable {
    let query: String
    let isCaseSensitive: Bool
    let context: DisplayContext

    /// Searches `items` in the background. Incomplete if the task is canceled.
    @concurrent
    func search(_ items: [(item: any DisplayItem, known: FindItem)]) async -> [FindItem] {
        await withTaskGroup(of: (start: Int, found: [FindItem]).self) { group in
            for start in stride(from: 0, to: items.count, by: 64) {
                group.addTask {
                    (start, items[start..<Swift.min(start + 64, items.count)].map { Task.isCancelled ? $0.known : search($0.item, $0.known) })
                }
            }
            let parts = await group.reduce(into: []) { $0.append($1) }
            return parts.sorted { $0.start < $1.start }.flatMap(\.found)
        }
    }

    private func search(_ item: any DisplayItem, _ known: FindItem) -> FindItem {
        var found = known
        if !found.isRead {
            let items = (item as? any ExpandableDisplayItem)?.expand(context: context) ?? [item]
            (found.parts, found.isRead) = (items.compactMap(part), true)
        }
        for index in found.parts.indices {
            found.parts[index].ranges = Self.ranges(of: query, in: found.parts[index].text, isCaseSensitive: isCaseSensitive)
        }
        return found
    }

    private func part(of item: any DisplayItem) -> FindItem.Part? {
        if let item = item as? TextItem {
            return FindItem.Part(id: item.id, text: DisplayController.ReadText(item.content.text, runs: [(0, item.content.runs)]))
        }
        return DisplayController.searchableText(of: item, context: context).map {
            FindItem.Part(id: item.id, text: DisplayController.ReadText($0, runs: []))
        }
    }

    /// Those in the item's own text, without overlaps, as Apple's text views find them.
    static func ranges(of query: String, in text: DisplayController.ReadText, isCaseSensitive: Bool) -> [Range<Int>] {
        let string = text.text as NSString
        var (ranges, start) = ([Range<Int>](), 0)
        while start < string.length {
            let found = string.range(
                of: query, options: isCaseSensitive ? [] : .caseInsensitive, range: NSRange(location: start, length: string.length - start))
            guard found.length > 0 else { break }
            let range = text.ownRange(of: found)
            // Two in the words of one attachment are in the same place.
            if range != ranges.last { ranges.append(range) }
            start = NSMaxRange(found)
        }
        return ranges
    }
}
