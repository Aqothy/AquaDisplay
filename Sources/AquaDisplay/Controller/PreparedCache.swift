/// The layouts of the items that were in view or near it.
struct PreparedCache {
    /// Rows far from the view are laid out again before they come back into it.
    static let byteBudget = 64 * 1024 * 1024

    private(set) var entries: [String: PreparedEntry] = [:]
    private var bytes = 0

    var isFull: Bool { bytes > Self.byteBudget }

    subscript(id: String) -> PreparedEntry? { entries[id] }

    /// Returns the one that `entry` replaces.
    @discardableResult
    mutating func insert(_ entry: PreparedEntry) -> PreparedEntry? {
        let old = entries.updateValue(entry, forKey: entry.itemID)
        bytes += entry.content.retainedBytes - (old?.content.retainedBytes ?? 0)
        return old
    }

    mutating func remove(_ itemID: String) {
        bytes -= entries.removeValue(forKey: itemID)?.content.retainedBytes ?? 0
    }

    /// Drops all others.
    mutating func keep(_ itemIDs: [String]) {
        let old = entries
        self = PreparedCache()
        for id in itemIDs { old[id].map { _ = insert($0) } }
    }
}
