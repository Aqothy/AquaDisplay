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

    /// An item's text as it is read aloud, which has the words of its attachments in their places.
    struct ReadText {
        let text: String
        /// Where those words are. In the item's own text, each attachment is one character.
        private var attachments: [Range<Int>] = []

        init(_ item: any SelectablePreparedItem) {
            let text = NSMutableString(string: item.selectableString)
            var growth = 0
            for segment in item.textSegments {
                for run in segment.layout.prepared.runs {
                    guard let words = run.style.attachment?.text else { continue }
                    let place = segment.start + run.range.lowerBound + growth
                    text.replaceCharacters(in: NSRange(location: place, length: 1), with: words)
                    attachments.append(place..<place + words.utf16.count)
                    growth += words.utf16.count - 1
                }
            }
            self.text = text as String
        }

        /// Where `range` of the item's own text is in this one.
        func range(of range: Range<Int>) -> NSRange {
            func place(_ offset: Int) -> Int {
                attachments.reduce(offset) { $1.lowerBound < $0 ? $0 + $1.count - 1 : $0 }
            }
            return NSRange(place(range.lowerBound)..<place(range.upperBound))
        }

        /// What the characters in `range`, which isn't empty, are in the item's own text.
        func ownRange(of range: NSRange) -> Range<Int> {
            func offset(_ place: Int) -> Int {
                let before = attachments.prefix { $0.upperBound <= place }
                let start = attachments.dropFirst(before.count).first.map { min(place, $0.lowerBound) } ?? place
                return before.reduce(start) { $0 - $1.count + 1 }
            }
            return offset(range.lowerBound)..<offset(range.upperBound - 1) + 1
        }
    }

    /// The links in the text of the item at `index` in reading order, with their UTF-16 offsets in it. One with parts in
    /// other styles is one link.
    func links(inItemAt index: Int) -> [(range: Range<Int>, text: String, url: URL)] {
        guard let item = currentSelectablePrepared(id: items[index].id, at: index) else { return [] }
        let segments = item.textSegments
        guard segments.contains(where: { !$0.layout.links.isEmpty }) else { return [] }
        let read = ReadText(item)
        var found: [(range: Range<Int>, text: String, url: URL)] = []
        for segment in segments {
            var ranges: [(link: Int, range: Range<Int>)] = []
            for run in segment.layout.prepared.runs {
                guard let link = run.style.linkIndex, segment.layout.links.indices.contains(link) else { continue }
                if let last = ranges.last, last.link == link, last.range.upperBound == run.range.lowerBound {
                    ranges[ranges.count - 1].range = last.range.lowerBound..<run.range.upperBound
                } else {
                    ranges.append((link, run.range))
                }
            }
            for (link, range) in ranges {
                let own = range.lowerBound + segment.start..<range.upperBound + segment.start
                found.append((own, (read.text as NSString).substring(with: read.range(of: own)), segment.layout.links[link]))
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
        var index = start
        while items.indices.contains(index) {
            if let item = accessibleItem(at: index) { return item }
            index += step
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
