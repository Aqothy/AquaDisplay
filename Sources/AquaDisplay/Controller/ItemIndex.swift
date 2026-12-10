import Foundation

// One owner for item identity so every DisplayLayout stays pure geometry. Mid-list splices append
// to a shift log instead of rehashing every ID after the edit; lookups replay the (bounded) log.
// The span tree is rebuilt on the first query after a change: only selection reads it, while
// splices and streaming updates would otherwise pay an O(n) rebuild each.
/// ID → index, group-start, and selectable-span bookkeeping for a ``DisplayController``'s items.
struct ItemIndex: ~Copyable, Sendable {
    /// Splices logged before the position index is rebuilt instead of patched.
    static let maxLoggedEdits = 128
    /// Removed IDs beyond which, with duplicate IDs or scattered groups, rebuilding beats scanning for them.
    static let maxScannedRemovals = 16

    private struct Edit: Sendable { let start, removed, added: Int }
    private struct Entry: Sendable { let index, epoch: Int }

    private(set) var ids: [String] = []
    private(set) var groups: [String] = []
    private var spans: [Int] = []
    private var spanTree: [Int] = [0]
    private var isSpanTreeCurrent = true
    private var indices: [String: Entry] = [:]
    private var groupStarts: [String: Entry] = [:]
    private var edits: [Edit] = []
    private var hasDuplicateIDs = false
    private var hasScatteredGroups = false

    var count: Int { ids.count }

    /// Moves the contents out, leaving an empty index (to release large lists off the main thread).
    mutating func take() -> ItemIndex {
        let taken = self
        self = ItemIndex()
        return taken
    }

    func index(for id: String) -> Int? {
        guard let entry = indices[id] else { return nil }
        return resolve(entry)
    }

    /// Current index of each of `ids`, in one pass.
    func indices(of ids: [String]) -> [Int?] {
        var result: [Int?] = []
        result.reserveCapacity(ids.count)
        for id in ids { result.append(index(for: id)) }
        return result
    }

    func groupStart(for group: String) -> Int? {
        guard let entry = groupStarts[group] else { return nil }
        return resolve(entry)
    }

    /// End (exclusive) of the contiguous run of `groups[start]` beginning at `start`.
    func groupEnd(from start: Int) -> Int {
        var end = start + 1
        while end < groups.count, groups[end] == groups[start] { end += 1 }
        return end
    }

    @inline(__always) func isSelectable(at index: Int) -> Bool { spans[index] > 0 }

    // `spans[index]` is `1 + utf16Length` for selectable items (1 accounts for the inter-item break).
    @inline(__always) func hasSelectableText(at index: Int) -> Bool { spans[index] > 1 }

    /// Sum of selectable spans over `range`, O(log n) once the span tree is current.
    mutating func selectableSpan(in range: Range<Int>) -> Int {
        if !isSpanTreeCurrent { rebuildSpanTree() }
        return prefix(range.upperBound) - prefix(range.lowerBound)
    }

    mutating func setSelectableSpan(_ span: Int, at index: Int) {
        let delta = span - spans[index]
        guard delta != 0 else { return }
        spans[index] += delta
        guard isSpanTreeCurrent else { return }
        var node = index + 1
        while node < spanTree.count {
            spanTree[node] += delta
            node += node & -node
        }
    }

    mutating func replaceAll(ids: [String], groups: [String], spans: [Int]) {
        self.ids = ids
        self.groups = groups
        self.spans = spans
        isSpanTreeCurrent = false
        rebuildIndex()
    }

    mutating func replace(_ range: Range<Int>, ids newIDs: [String], groups newGroups: [String], spans newSpans: [Int])
    {
        let start = range.lowerBound
        let isTail = range.upperBound == ids.count
        let delta = newIDs.count - range.count

        if delta == 0 {
            var unchanged = true
            for i in 0..<newIDs.count {
                if ids[start + i] != newIDs[i] || groups[start + i] != newGroups[i] {
                    unchanged = false
                }
                setSelectableSpan(newSpans[i], at: start + i)
            }
            if unchanged { return }
        }

        // Copied: slices would share the arrays being spliced and trigger COW.
        let removedIDs = Array(ids[range])
        let removedGroups = Array(groups[range])
        ids.replaceSubrange(range, with: newIDs)
        groups.replaceSubrange(range, with: newGroups)
        if delta != 0 {
            spans.replaceSubrange(range, with: newSpans)
            isSpanTreeCurrent = false
        }
        // A tail splice shifts no surviving position before `start`, so it needs no log entry.
        if !isTail {
            // Avoid O(removed * n) fallback scans when duplicates or scattered groups are present.
            if edits.count >= Self.maxLoggedEdits
                || ((hasDuplicateIDs || hasScatteredGroups) && removedIDs.count > Self.maxScannedRemovals)
            {
                rebuildIndex()
                return
            }
            edits.append(Edit(start: start, removed: range.count, added: newIDs.count))
        }
        let epoch = edits.count

        if isTail {
            for oldID in removedIDs {
                if let pos = index(for: oldID), pos >= start { indices[oldID] = nil }
            }
            var lastGroup: String?
            for oldGroup in removedGroups where oldGroup != lastGroup {
                lastGroup = oldGroup
                if let pos = groupStart(for: oldGroup), pos >= start { groupStarts[oldGroup] = nil }
            }
        } else {
            for oldID in removedIDs where index(for: oldID) == nil {
                let next = hasDuplicateIDs ? ids.firstIndex(of: oldID) : nil
                indices[oldID] = next.map { Entry(index: $0, epoch: epoch) }
            }
            let after = start + newGroups.count
            if start > 0, after < groups.count, groups[start - 1] == groups[after],
                newGroups.contains(where: { $0 != groups[after] })
            {
                hasScatteredGroups = true
            }
            var lastGroup: String?
            for oldGroup in removedGroups where oldGroup != lastGroup {
                lastGroup = oldGroup
                guard groupStart(for: oldGroup) == nil else { continue }
                let next =
                    hasScatteredGroups
                    ? groups.firstIndex(of: oldGroup)
                    : after < groups.count && groups[after] == oldGroup ? after : nil
                groupStarts[oldGroup] = next.map { Entry(index: $0, epoch: epoch) }
            }
        }
        for i in 0..<newIDs.count {
            let pos = start + i
            let id = newIDs[i]
            if let existing = index(for: id) {
                if existing != pos {
                    hasDuplicateIDs = true
                    if pos < existing { indices[id] = Entry(index: pos, epoch: epoch) }
                }
            } else {
                indices[id] = Entry(index: pos, epoch: epoch)
            }
        }
        var lastGroup: String?
        for i in 0..<newGroups.count where newGroups[i] != lastGroup {
            let group = newGroups[i]
            lastGroup = group
            let pos = start + i
            if let existing = groupStart(for: group) {
                if pos < existing {
                    if groups[pos..<existing].contains(where: { $0 != group }) {
                        hasScatteredGroups = true
                    }
                    groupStarts[group] = Entry(index: pos, epoch: epoch)
                } else if pos > existing, pos > 0, groups[pos - 1] != group {
                    hasScatteredGroups = true
                }
            } else {
                groupStarts[group] = Entry(index: pos, epoch: epoch)
            }
        }
    }

    private func resolve(_ entry: Entry) -> Int? {
        var pos = entry.index
        for edit in edits[entry.epoch...] where pos >= edit.start {
            if pos < edit.start + edit.removed { return nil }
            pos += edit.added - edit.removed
        }
        return pos
    }

    private func prefix(_ count: Int) -> Int {
        var node = min(count, spans.count)
        var sum = 0
        while node > 0 {
            sum += spanTree[node]
            node -= node & -node
        }
        return sum
    }

    private mutating func rebuildIndex() {
        edits.removeAll(keepingCapacity: true)
        indices.removeAll(keepingCapacity: true)
        indices.reserveCapacity(ids.count)
        groupStarts.removeAll(keepingCapacity: true)
        hasDuplicateIDs = false
        hasScatteredGroups = false
        var lastGroup: String?
        for i in ids.indices {
            if indices[ids[i]] == nil {
                indices[ids[i]] = Entry(index: i, epoch: 0)
            } else {
                hasDuplicateIDs = true
            }
            if groups[i] != lastGroup {
                lastGroup = groups[i]
                if groupStarts[groups[i]] == nil {
                    groupStarts[groups[i]] = Entry(index: i, epoch: 0)
                } else {
                    hasScatteredGroups = true
                }
            }
        }
    }

    private mutating func rebuildSpanTree() {
        isSpanTreeCurrent = true
        spanTree.removeAll(keepingCapacity: true)
        spanTree.reserveCapacity(spans.count + 1)
        spanTree.append(0)
        spanTree.append(contentsOf: spans)
        let count = spans.count
        guard count > 0 else { return }
        for node in 1...count {
            let parent = node + (node & -node)
            if parent <= count { spanTree[parent] += spanTree[node] }
        }
    }
}
