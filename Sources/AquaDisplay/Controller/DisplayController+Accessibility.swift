import AquaText
public import CoreGraphics
import Foundation

/// What VoiceOver and other assistive apps are told of the items.
extension DisplayController {
    /// Resolved accessibility snapshot for one visible item, returned by ``accessibleItems(in:)``.
    public struct AccessibleItem {
        public let id: String
        public let index: Int
        public let frame: CGRect
        public let label: String
        public let role: DisplayAccessibilityDescriptor.Role
    }

    /// VoiceOver's items: those with `ids`, those in `visible` and a screen beyond either edge, and the nearest one
    /// before and after each however tall the items are, so moving to the next or previous element always
    /// finds the right one. Reaching an element scrolls it into view, which moves this window along.
    func accessibleItems(around visible: CGRect, and ids: [String] = []) -> [AccessibleItem] {
        let listed = Set(layout.indices(overlapping: visible.insetBy(dx: 0, dy: -visible.height)))
            .union(ids.compactMap { itemIndex.index(for: $0) })
        var found: [Int: AccessibleItem] = [:]
        for index in listed {
            found[index] = accessibleItem(at: index)
            for step in [-1, 1] where !listed.contains(index + step) {
                if let item = nearestAccessibleItem(from: index + step, step: step) { found[item.index] = item }
            }
        }
        return found.values.sorted { $0.index < $1.index }
    }

    /// Returns VoiceOver accessibility descriptors for items overlapping `rect` in document
    /// coordinates.
    public func accessibleItems(in rect: CGRect) -> [AccessibleItem] {
        layout.indices(overlapping: rect).compactMap(accessibleItem(at:))
    }

    /// The links in the text of the item at `index` in reading order, with their UTF-16 offsets in it. One with parts in
    /// other styles is one link.
    func links(inItemAt index: Int) -> [(range: Range<Int>, text: String, url: URL)] {
        guard let item = currentSelectablePrepared(id: items[index].id, at: index) else { return [] }
        var found: [(range: Range<Int>, text: String, url: URL)] = []
        for segment in item.textSegments where !segment.layout.links.isEmpty {
            var ranges: [(link: Int, range: Range<Int>)] = []
            for run in segment.layout.prepared.runs {
                guard let link = run.style.linkIndex, segment.layout.links.indices.contains(link) else { continue }
                if let last = ranges.last, last.link == link, last.range.upperBound == run.range.lowerBound {
                    ranges[ranges.count - 1].range = last.range.lowerBound..<run.range.upperBound
                } else {
                    ranges.append((link, run.range))
                }
            }
            let string = segment.layout.string as NSString
            for (link, range) in ranges {
                found.append(
                    (range.lowerBound + segment.start..<range.upperBound + segment.start,
                        string.substring(with: NSRange(range)), segment.layout.links[link]))
            }
        }
        return found
    }

    /// The parts of its lines that a link, or other text, covers, in document coordinates.
    func textRects(_ range: Range<Int>, inItem id: String, scrollX: (String) -> CGFloat) -> [CGRect] {
        guard let index = itemIndex.index(for: id) else { return [] }
        return selectionRects(
            inItemAt: index, start: (index, range.lowerBound), end: (index, range.upperBound), scrollX: scrollX)
    }

    private func nearestAccessibleItem(from start: Int, step: Int) -> AccessibleItem? {
        let end = step > 0 ? min(items.count, start + 64) : max(-1, start - 64)
        for i in stride(from: start, to: end, by: step) where items.indices.contains(i) {
            if let item = accessibleItem(at: i) { return item }
        }
        return nil
    }

    private func accessibleItem(at i: Int) -> AccessibleItem? {
        let item = items[i]
        let frame = layout.frame(forItemAt: i)
        if let d = (item as? any AccessibleDisplayItem)?.accessibilityDescriptor(context: context) {
            return AccessibleItem(id: item.id, index: i, frame: frame, label: d.label, role: d.role)
        }
        if let text = selectableText(ofItemAt: i), !text.isEmpty {
            return AccessibleItem(id: item.id, index: i, frame: frame, label: text, role: .staticText)
        }
        return nil
    }
}
