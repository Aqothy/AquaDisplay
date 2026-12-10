import CoreGraphics
import Foundation

/// Memory-bounded cache of ``PreparedEntry`` values keyed by item ID.
///
/// Tracks retained bytes incrementally and evicts farthest-from-viewport entries so
/// `Dictionary` lookups never suffer hash-bucket primary clustering.
struct PreparedCache: Sendable {
    static let byteBudget = 32 * 1024 * 1024
    private static let trimStepBytes = 8 * 1024 * 1024

    private(set) var entries: [String: PreparedEntry] = [:]
    private(set) var bytes = 0
    private var nextTrimBytes: Int
    let byteBudget: Int

    init(byteBudget: Int = Self.byteBudget) {
        self.byteBudget = byteBudget
        nextTrimBytes = byteBudget
    }

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }
    var isAtBudget: Bool { bytes >= byteBudget }

    subscript(id: String) -> PreparedEntry? { entries[id] }

    @discardableResult
    mutating func insert(_ entry: PreparedEntry) -> PreparedEntry? {
        let old = entries.updateValue(entry, forKey: entry.itemID)
        if let old {
            bytes -= max(0, old.content.retainedBytes)
        }
        bytes += max(0, entry.content.retainedBytes)
        return old
    }

    @discardableResult
    mutating func remove(_ itemID: String) -> PreparedEntry? {
        let old = entries.removeValue(forKey: itemID)
        bytes -= max(0, old?.content.retainedBytes ?? 0)
        return old
    }

    mutating func removeAll(notIn keptIDs: Set<String>) -> [PreparedEntry] {
        var dropped: [PreparedEntry] = []
        for id in entries.keys where !keptIDs.contains(id) {
            if let old = remove(id) { dropped.append(old) }
        }
        return dropped
    }

    mutating func markTrimDue() {
        nextTrimBytes = byteBudget
    }

    /// Evicts entries farthest outside `keepRange` until retained bytes drop to 75% of
    /// ``byteBudget``, keeping `protectedIDs` (such as selection endpoints). Returns evicted
    /// entries for off-main release.
    mutating func trim(
        protecting protectedIDs: (String?, String?),
        keepRange: ClosedRange<CGFloat>,
        frameForID: (String) -> CGRect?
    ) -> [PreparedEntry] {
        guard bytes > nextTrimBytes else { return [] }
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
        // Evict farthest items first. Evicting a prefix in `Dictionary.keys` (hash-bucket) order
        // clears only low buckets while leaving high buckets packed solid, causing primary
        // clustering that degrades dictionary lookups by ~100x.
        candidates.sort { $0.distance > $1.distance }
        // Trimming well below the budget leaves room to grow before the next trim.
        let target = (byteBudget * 3) / 4
        var evicted: [PreparedEntry] = []
        for candidate in candidates where bytes > target {
            if let old = remove(candidate.id) { evicted.append(old) }
        }
        nextTrimBytes = max(byteBudget, bytes + Self.trimStepBytes)
        return evicted
    }

    /// Keeps only entries in `keptIDs` in O(k) by swapping out the old dictionary whole for
    /// off-main release (used on detach and memory warnings).
    mutating func dropFar(keeping keptIDs: [String]) -> [String: PreparedEntry] {
        guard !entries.isEmpty else { return [:] }
        let old = entries
        entries = [:]
        bytes = 0
        for id in keptIDs {
            if let entry = old[id] { insert(entry) }
        }
        nextTrimBytes = byteBudget
        return old
    }

    /// Moves all cached entries out for off-main teardown during `deinit`.
    mutating func takeAll() -> [String: PreparedEntry] {
        let taken = entries
        entries = [:]
        bytes = 0
        return taken
    }
}
