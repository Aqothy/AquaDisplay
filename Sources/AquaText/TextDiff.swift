public import CoreGraphics
import Foundation

/// Incremental diff utilities used to skip redrawing unchanged prefixes of streaming text.
public enum TextDiff {
    /// Returns the height in points from the top of `before` and `after` whose rendered pixels are
    /// guaranteed to be identical.
    ///
    /// Returns `.infinity` when every line is the same, whatever a line limit hides. Otherwise ends
    /// above everything the first differing line can paint, including accents past its top. So it is
    /// negative when those can rise into what is above the text.
    public static func unchangedHeight(_ before: TextLayout, _ after: TextLayout) -> CGFloat {
        if before.prepared === after.prepared && before.availableWidth == after.availableWidth {
            return .infinity
        }
        let overhang = max(before.overhang.above, after.overhang.above)
        guard before.prepared.options == after.prepared.options else { return -overhang }

        let firstDiffUTF16 =
            before.prepared === after.prepared
            ? Int.max
            : firstDifferingUTF16(
                (before.prepared.text, before.prepared.runs), (after.prepared.text, after.prepared.runs),
                knownLength: before.prepared.length)
        /// The top of line `index`, the first that differs. Where text runs in both directions, a change can turn the
        /// text above it around too, so there the top of its paragraph.
        func top(ofLine index: Int, _ line: TextLine) -> CGFloat {
            guard firstDiffUTF16 != .max else { return line.top }
            let string = before.prepared.string
            var first = index
            while first > 0, case let above = before.lines[first - 1], !above.range.isEmpty,
                [before, after].contains(where: { $0.prepared.paragraphs[above.paragraphIndex].hasBiDiUnits }),
                !TextLayoutEngine.isBiDiParagraphSeparator(string.character(at: above.range.upperBound - 1))
            { first -= 1 }
            return first < index ? before.lines[first].top : line.top
        }
        let shared = min(before.lines.count, after.lines.count)
        for index in 0..<shared {
            let old = before.lines[index]
            let new = after.lines[index]
            // An empty line's ellipsis looks like the character after it.
            let drawnEnd = old.range.upperBound + (old.isTruncated && old.range.isEmpty ? 1 : 0)
            // A line that is cut shows as much as fits.
            let isCutAlike = !old.isTruncated || before.availableWidth == after.availableWidth
            guard old == new, isCutAlike, drawnEnd <= firstDiffUTF16 else {
                return top(ofLine: index, old.top < new.top ? old : new) - overhang
            }
        }
        if before.lines.count == after.lines.count { return .infinity }
        let extra = shared < before.lines.count ? before.lines[shared] : after.lines[shared]
        return top(ofLine: shared, extra) - overhang
    }

    /// Where the text or its style first differs, or `Int.max` if neither does.
    static func firstDifferingUTF16(
        _ a: (text: String, runs: [StyledRun]), _ b: (text: String, runs: [StyledRun]), knownLength: Int? = nil
    ) -> Int {
        min(firstDifferingUTF16(a.text, b.text, knownLength: knownLength), firstDifferingRun(a.runs, b.runs))
    }

    static func firstDifferingRun(_ a: [StyledRun], _ b: [StyledRun]) -> Int {
        guard let run = zip(a, b).first(where: { $0 != $1 }) else {
            let extra = (a.count < b.count ? b[a.count...] : a[b.count...]).first
            return extra?.range.lowerBound ?? .max
        }
        var longer = run.0
        longer.range = run.1.range
        // One that only got longer or shorter differs from where the shorter one ends.
        return longer == run.1 && run.0.range.lowerBound == run.1.range.lowerBound
            ? min(run.0.range.upperBound, run.1.range.upperBound)
            : min(run.0.range.lowerBound, run.1.range.lowerBound)
    }

    /// Where the first character starts that isn't the same in both, or `Int.max` if they are equal.
    package static func firstDifferingUTF16(_ a: String, _ b: String, knownLength: Int? = nil) -> Int {
        commonPrefix(a, b, knownLength: knownLength)?.utf16 ?? .max
    }

    /// UTF-8 byte count and UTF-16 code unit count of the shared prefix of `a` and `b`, or `nil` if they are equal.
    static func commonPrefix(_ a: String, _ b: String, knownLength: Int? = nil) -> (utf8: Int, utf16: Int)? {
        var (a, b) = (a, b)
        let byte = a.withUTF8 { a in
            b.withUTF8 { b -> Int? in
                var (same, end) = (0, min(a.count, b.count))
                // In a debug build, a loop over the bytes of a long answer would take most of a frame.
                while same < end {
                    let middle = (same + end + 1) / 2
                    let isSame = memcmp(a[same...].rebased, b[same...].rebased, middle - same) == 0
                    (same, end) = isSame ? (middle, end) : (same, middle - 1)
                }
                if same == a.count, same == b.count { return nil }
                while same > 0, same < a.count, UTF8.isContinuation(a[same]) { same -= 1 }
                return same
            }
        }
        return byte.map { byte in
            let index = a.utf8.index(a.startIndex, offsetBy: byte)
            let utf16 =
                if let knownLength, byte > a.utf8.count / 2 {
                    knownLength - a.utf16.distance(from: index, to: a.endIndex)
                } else {
                    a.utf16.distance(from: a.startIndex, to: index)
                }
            return (byte, utf16)
        }
    }
}

extension Slice<UnsafeBufferPointer<UInt8>> {
    fileprivate var rebased: UnsafePointer<UInt8>? { UnsafeBufferPointer(rebasing: self).baseAddress }
}
