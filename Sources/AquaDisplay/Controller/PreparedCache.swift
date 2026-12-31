import CoreGraphics
import Foundation

extension PreparedEntry {
    /// The bytes it counts for. A small row counts for more than it has: it is laid out again at once, and finding the
    /// farthest of many takes long, a millisecond for the 4,096 that fit.
    var cost: Int { max(16 * 1024, content.retainedBytes) }
}

struct PreparedCache: Sendable {
    // A chat of 10 MB. A huge message can take longer to lay out again than a frame waits, which leaves it empty.
    static let byteBudget = 64 * 1024 * 1024

    private(set) var entries: [String: PreparedEntry] = [:]
    private(set) var bytes = 0
    let byteBudget: Int

    init(byteBudget: Int = Self.byteBudget) {
        self.byteBudget = byteBudget
    }

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    subscript(id: String) -> PreparedEntry? { entries[id] }

    @discardableResult
    mutating func insert(_ entry: PreparedEntry) -> PreparedEntry? {
        let old = entries.updateValue(entry, forKey: entry.itemID)
        bytes += entry.cost - (old?.cost ?? 0)
        return old
    }

    @discardableResult
    mutating func remove(_ itemID: String) -> PreparedEntry? {
        let old = entries.removeValue(forKey: itemID)
        bytes -= old?.cost ?? 0
        return old
    }

    mutating func trim(
        protecting protectedIDs: (String?, String?),
        keepRange: ClosedRange<CGFloat>,
        frameForID: (String) -> CGRect?
    ) -> [PreparedEntry] {
        guard bytes > byteBudget else { return [] }
        var candidates: [(distance: CGFloat, id: String)] = []
        candidates.reserveCapacity(entries.count)
        for id in entries.keys where id != protectedIDs.0 && id != protectedIDs.1 {
            guard let frame = frameForID(id) else {
                candidates.append((.greatestFiniteMagnitude, id))
                continue
            }
            let distance = max(keepRange.lowerBound - frame.maxY, frame.minY - keepRange.upperBound)
            if distance > 0 { candidates.append((distance, id)) }
        }
        // The farthest first. Never in the dictionary's own order: that empties its first buckets and leaves the
        // others full, which makes lookups very slow.
        candidates.sort { $0.distance > $1.distance }
        let target = (byteBudget * 3) / 4
        var evicted: [PreparedEntry] = []
        for candidate in candidates where bytes > target {
            if let old = remove(candidate.id) { evicted.append(old) }
        }
        return evicted
    }

    mutating func dropFar(keeping keptIDs: [String]) -> [String: PreparedEntry] {
        guard !entries.isEmpty else { return [:] }
        let old = entries
        entries = [:]
        bytes = 0
        for id in keptIDs {
            if let entry = old[id] { insert(entry) }
        }
        return old
    }

    mutating func takeAll() -> [String: PreparedEntry] {
        let taken = entries
        entries = [:]
        bytes = 0
        return taken
    }
}
