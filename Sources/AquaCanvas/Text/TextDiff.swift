import CoreGraphics
import Foundation

public enum TextDiff {
    public static func unchangedHeight(_ before: TextLayout, _ after: TextLayout) -> CGFloat {
        if before.prepared === after.prepared && before.availableWidth == after.availableWidth {
            return .infinity
        }
        guard before.prepared.options == after.prepared.options else { return 0 }

        let firstDiffUTF16 =
            before.prepared === after.prepared
            ? Int.max
            : firstDifferingUTF16(
                before.prepared.text, after.prepared.text, oldRuns: before.prepared.runs,
                newRuns: after.prepared.runs)
        let shared = min(before.lines.count, after.lines.count)
        let margin: CGFloat = 2
        for index in 0..<shared {
            let old = before.lines[index]
            let new = after.lines[index]
            guard old == new, old.range.upperBound <= firstDiffUTF16 else {
                return max(0, min(old.top, new.top) - margin)
            }
            if before.prepared.hasParagraphDecorations || after.prepared.hasParagraphDecorations {
                let oldPara =
                    before.prepared.paragraphs.indices.contains(old.paragraphIndex)
                    ? before.prepared.paragraphs[old.paragraphIndex].styled : nil
                let newPara =
                    after.prepared.paragraphs.indices.contains(new.paragraphIndex)
                    ? after.prepared.paragraphs[new.paragraphIndex].styled : nil
                if oldPara?.quoteBars != newPara?.quoteBars || oldPara?.isRule != newPara?.isRule
                    || oldPara?.taskMarker?.x != newPara?.taskMarker?.x
                    || oldPara?.taskMarker?.checked != newPara?.taskMarker?.checked
                    || (oldPara?.isRule == true && before.availableWidth != after.availableWidth)
                {
                    return max(
                        0, min(old.top, new.top) - max(margin, max(old.gapAbove, new.gapAbove)))
                }
            }
        }
        if before.lines.count == after.lines.count {
            return firstDiffUTF16 == Int.max
                ? .infinity : max(0, min(before.size.height, after.size.height) - margin)
        }
        let extra = shared < before.lines.count ? before.lines[shared] : after.lines[shared]
        let extraGap =
            (before.prepared.hasParagraphDecorations || after.prepared.hasParagraphDecorations)
            ? extra.gapAbove : 0
        return max(0, extra.top - max(margin, extraGap))
    }

    private static func firstDifferingUTF16(
        _ a: String, _ b: String, oldRuns: [StyledRun], newRuns: [StyledRun]
    ) -> Int {
        let textDiff = firstDifferingUTF16(a, b)
        var runDiff = Int.max
        let sharedRuns = min(oldRuns.count, newRuns.count)
        for i in 0..<sharedRuns {
            let x = oldRuns[i]
            let y = newRuns[i]
            if x != y {
                if x.style == y.style && x.tabInterval == y.tabInterval
                    && CFEqual(x.font.font, y.font.font)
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

    public static func firstDifferingUTF16(_ a: String, _ b: String) -> Int {
        guard let byte = firstDifferingByte(a, b) else { return Int.max }
        var a = a
        let scalarStart = a.withUTF8 { bytes in
            var start = byte
            while start > 0, start < bytes.count, bytes[start] & 0xC0 == 0x80 { start -= 1 }
            return start
        }
        return a.utf16.distance(
            from: a.startIndex, to: a.utf8.index(a.startIndex, offsetBy: scalarStart))
    }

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
