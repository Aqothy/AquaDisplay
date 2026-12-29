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
        let overhang = max(before.prepared.overhang.above, after.prepared.overhang.above)
        guard before.prepared.options == after.prepared.options else { return -overhang }

        let firstDiffUTF16 =
            before.prepared === after.prepared
            ? Int.max
            : firstDifferingUTF16(
                before.prepared.text, after.prepared.text, oldRuns: before.prepared.runs,
                newRuns: after.prepared.runs, aUTF16Length: before.prepared.length)
        /// The top of line `index`, the first that differs. Where text runs in both directions, a change can turn the
        /// text above it around too, so there the top of its paragraph.
        func top(ofLine index: Int, _ line: TextLine) -> CGFloat {
            guard firstDiffUTF16 != .max else { return line.top }
            let string = before.prepared.text as NSString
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

    private static func firstDifferingUTF16(
        _ a: String, _ b: String, oldRuns: [StyledRun], newRuns: [StyledRun],
        aUTF16Length: Int? = nil
    ) -> Int {
        let textDiff = firstDifferingUTF16(a, b, aUTF16Length: aUTF16Length)
        var runDiff = Int.max
        let sharedRuns = min(oldRuns.count, newRuns.count)
        for i in 0..<sharedRuns {
            let x = oldRuns[i]
            let y = newRuns[i]
            if x != y {
                if x.style == y.style && x.tabInterval == y.tabInterval
                    && x.font == y.font
                    && x.range.lowerBound == y.range.lowerBound
                {
                    runDiff = min(x.range.upperBound, y.range.upperBound)
                } else {
                    runDiff = min(x.range.lowerBound, y.range.lowerBound)
                }
                break
            }
        }
        if runDiff == Int.max && oldRuns.count != newRuns.count {
            let extra = sharedRuns < oldRuns.count ? oldRuns[sharedRuns] : newRuns[sharedRuns]
            runDiff = extra.range.lowerBound
        }
        return min(textDiff, runDiff)
    }

    static func firstDifferingUTF16(_ a: String, _ b: String, aUTF16Length: Int? = nil) -> Int {
        guard let byte = firstDifferingByte(a, b) else { return Int.max }
        var a = a
        return a.withUTF8 { bytes in
            var start = byte
            while start > 0, start < bytes.count, UTF8.isContinuation(bytes[start]) { start -= 1 }
            if let total = aUTF16Length {
                if start == bytes.count { return total }
                if bytes.count - start < start {
                    return total - utf16Length(of: bytes[start..<bytes.count])
                }
            }
            return utf16Length(of: bytes[..<start])
        }
    }

    private static func utf16Length(of bytes: Slice<UnsafeBufferPointer<UInt8>>) -> Int {
        var count = 0
        for b in bytes {
            if b < 0x80 {
                count += 1
            } else if b >= 0xF0 {
                count += 2
            } else if b >= 0xC0 {
                count += 1
            }
        }
        return count
    }

    /// Returns the UTF-8 byte offset of the first byte where `a` and `b` differ, or `nil` when
    /// the strings are equal.
    public static func firstDifferingByte(_ a: String, _ b: String) -> Int? {
        var a = a
        var b = b
        return a.withUTF8 { x in
            b.withUTF8 { y in
                let shared = min(x.count, y.count)
                guard shared > 0, let xBase = x.baseAddress, let yBase = y.baseAddress else {
                    return x.count == y.count ? nil : 0
                }
                if memcmp(xBase, yBase, shared) == 0 { return x.count == y.count ? nil : shared }
                var low = 0
                var high = shared
                while low < high {
                    let mid = (low + high) / 2
                    if memcmp(xBase + low, yBase + low, mid - low + 1) == 0 {
                        low = mid + 1
                    } else {
                        high = mid
                    }
                }
                return low
            }
        }
    }
}
