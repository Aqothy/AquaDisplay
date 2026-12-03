import CoreGraphics
import Foundation

extension PreparedText {
    static func isPurePrintableASCIIOrLF(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = bytes.baseAddress else { return true }
        let count = bytes.count
        var i = 0
        let (spVec, hiVec) = (SIMD16<UInt8>(repeating: 0x20), SIMD16<UInt8>(repeating: 0x7E))
        let lfVec = SIMD16<UInt8>(repeating: 0x0A)
        while i + 16 <= count {
            let v = UnsafeRawPointer(base + i).loadUnaligned(as: SIMD16<UInt8>.self)
            if any((v .> hiVec) .| ((v .< spVec) .& (v .!= lfVec))) { return false }
            i += 16
        }
        while i < count {
            let b = base[i]
            if b > 0x7E || (b < 0x20 && b != 0x0A) { return false }
            i += 1
        }
        return true
    }

    // Fused single-pass ASCII UAX #14 tokenizer, space-splitter, and width accumulator (zero intermediate array).
    static func preparePureASCIIParagraph<Unit: UnsignedInteger>(
        styled: StyledParagraph, range: Range<Int>, runSlice: Range<Int>, allRuns: [StyledRun],
        units: UnsafeBufferPointer<Unit>, fonts: RunFonts, leadingBOM: Bool = false
    ) -> Paragraph {
        let (bomShift, n) = (leadingBOM ? 1 : 0, units.count)
        let origin = range.lowerBound + bomShift
        var segmentMetrics = SegmentMetrics(defaultMetrics: fonts.defaultMetrics)
        var segs: [PreparedSegment] = []

        if n == 0 {  // The paragraph is only the BOM.
            segs.append(
                PreparedSegment(
                    end: 1, totalWidth: 0, visibleWidth: 0,
                    metricsIndex: segmentMetrics.index(of: fonts.defaultMetrics),
                    isPrimaryOpp: true))
        } else {
            segs.reserveCapacity(max(8, n / 5))
            var runIdx = runSlice.lowerBound
            var tot: Double = 0
            var vis: Double = 0
            var visEnd = 0
            var segM = leadingBOM ? fonts.defaultMetrics : LineFontMetrics.zero
            var lb = ASCIILBState()

            asciiLBClass.withUnsafeBufferPointer { cBuf in
                asciiPairAction.withUnsafeBufferPointer { pBuf in
                    var i = 0
                    while i < n {
                        while runIdx + 1 < runSlice.upperBound,
                            origin + i >= allRuns[runIdx].range.upperBound
                        { runIdx += 1 }
                        let table = fonts.tables[runIdx - runSlice.lowerBound]
                        let (hasKern, runMetrics) = (table.hasASCIIKerning, table.baseMetrics)
                        let chunkEnd = min(n, max(i + 1, allRuns[runIdx].range.upperBound - origin))
                        segM.formMax(runMetrics)
                        table.asciiWidths.withUnsafeBufferPointer { wBuf in
                            table.asciiKern.withUnsafeBufferPointer { kBuf in
                                while i < chunkEnd {
                                    var u = Int(units[i])
                                    var c = cBuf[u]
                                    // Fast inner loop for contiguous AL (letter) runs: AL never breaks before any class.
                                    if c == 14 && i + 1 < chunkEnd {
                                        lb = ASCIILBState(nonSPBefore: 14)
                                        if hasKern {
                                            repeat {
                                                let next = Int(units[i + 1])
                                                tot +=
                                                    Double(wBuf[u])
                                                    + Double(kBuf[u &* 128 &+ next])
                                                i += 1
                                                u = next
                                                c = cBuf[u]
                                            } while c == 14 && i + 1 < chunkEnd
                                        } else {
                                            repeat {
                                                tot += Double(wBuf[u])
                                                i += 1
                                                u = Int(units[i])
                                                c = cBuf[u]
                                            } while c == 14 && i + 1 < chunkEnd
                                        }
                                        vis = tot
                                        visEnd = i
                                    }

                                    let nextIdx = i + 1
                                    if c == 0 {
                                        segs.append(
                                            PreparedSegment(
                                                end: nextIdx + bomShift, totalWidth: tot,
                                                visibleWidth: vis,
                                                metricsIndex: segmentMetrics.index(of: segM),
                                                isPrimaryOpp: true, isHardBreak: true))
                                        tot = 0
                                        vis = 0
                                        visEnd = nextIdx
                                        segM = nextIdx < chunkEnd ? runMetrics : .zero
                                        lb = ASCIILBState()
                                        i = nextIdx
                                        continue
                                    }
                                    var w = Double(wBuf[u])
                                    if hasKern, nextIdx < chunkEnd {
                                        w += Double(kBuf[u &* 128 &+ Int(units[nextIdx])])
                                    }
                                    tot += w
                                    if c != 1 {
                                        vis = tot
                                        visEnd = nextIdx
                                    }

                                    let (prevNonSP, prevInNum) = lb.advance(c)
                                    let nc = nextIdx < n ? cBuf[Int(units[nextIdx])] : 255
                                    if nc == 0 || nc == 1 {
                                        i = nextIdx
                                        continue
                                    }
                                    let action = nc == 255 ? 1 : pBuf[(Int(c) << 4) | Int(nc)]
                                    let allow =
                                        action == 1
                                        || (action > 1
                                            && Self.allowsBreak(
                                                action, units: units, cBuf: cBuf, i: i,
                                                nextIdx: nextIdx, n: n, prevNonSP: prevNonSP,
                                                prevInNum: prevInNum, numClosed: lb.numClosed))
                                    if allow || c == 1 {
                                        segs.append(
                                            PreparedSegment(
                                                end: nextIdx + bomShift, totalWidth: tot,
                                                visibleWidth: vis,
                                                metricsIndex: segmentMetrics.index(of: segM),
                                                isPrimaryOpp: allow,
                                                hasTrailingSpace: visEnd < nextIdx))
                                        tot = 0
                                        vis = 0
                                        visEnd = nextIdx
                                        segM = nextIdx < chunkEnd ? runMetrics : .zero
                                    }
                                    i = nextIdx
                                }
                            }
                        }
                    }
                }
            }
        }

        return Paragraph(
            styled: styled, range: range, runSlice: runSlice, isRTL: false,
            defaultMetrics: segmentMetrics.defaultMetrics, extraMetrics: segmentMetrics.extras,
            content: .segments(segs), isPureASCII: !leadingBOM,
            hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: false)
    }

    // MARK: - UAX #14 ASCII Line-Break Tables

    private struct ASCIILBState {
        var nonSPBefore: UInt8 = 255
        var inNumeric = false
        var numClosed = false

        @inline(__always) mutating func advance(_ c: UInt8) -> (prevNonSP: UInt8, prevInNum: Bool) {
            let (prevNonSP, prevInNum) = (nonSPBefore, inNumeric)
            if c != 1 { nonSPBefore = c }
            inNumeric = c == 13 || ((c == 7 || c == 8) && prevInNum)
            numClosed = (c == 3 || c == 4) && prevInNum
            return (prevNonSP, prevInNum)
        }
    }

    private static let asciiLBClass: [UInt8] = {
        var t = [UInt8](repeating: 14, count: 128)  // 14 = AL
        t[0x0A] = 0
        t[0x20] = 1
        for c in "([{".utf8 { t[Int(c)] = 2 }
        for c in ")]".utf8 { t[Int(c)] = 3 }
        t[Int(UInt8(ascii: "}"))] = 4
        for c in "\"'".utf8 { t[Int(c)] = 5 }
        for c in "!?".utf8 { t[Int(c)] = 6 }
        t[Int(UInt8(ascii: "/"))] = 7
        for c in ",.:;".utf8 { t[Int(c)] = 8 }
        t[Int(UInt8(ascii: "-"))] = 9
        t[Int(UInt8(ascii: "|"))] = 10
        for c in "$+\\".utf8 { t[Int(c)] = 11 }
        t[Int(UInt8(ascii: "%"))] = 12
        for c in UInt8(ascii: "0")...UInt8(ascii: "9") { t[Int(c)] = 13 }
        return t
    }()

    // 16x16 UAX #14 ASCII pair action table: 0=never, 1=always, 2=SP(!OP), 3=SP+IS(next NU),
    // 4=SY(!prevInNum), 5=CL/CP(!numClosed), 6=IS(!prevInNum), 7=HY+AL(prev not SP/LF), 8=PR/PO+OP(not numeric after OP).
    private static let asciiPairAction: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 256)
        for nc in 2...14 where ![3, 4, 6, 7].contains(nc) { t[(1 << 4) | nc] = nc == 8 ? 3 : 2 }
        for c in [6, 10] { for nc in [2, 11, 12, 13, 14] { t[(c << 4) | nc] = 1 } }
        for nc in [2, 14] { t[(7 << 4) | nc] = 1 }
        for nc in [11, 12, 13] { t[(7 << 4) | nc] = 4 }
        for nc in [2, 13, 14] { t[(4 << 4) | nc] = 1 }
        for nc in [11, 12] {
            t[(4 << 4) | nc] = 5
            t[(3 << 4) | nc] = 5
            t[(8 << 4) | nc] = 6
        }
        t[(3 << 4) | 2] = 1
        t[(8 << 4) | 2] = 1
        for nc in [2, 11, 12] { t[(9 << 4) | nc] = 1 }
        t[(9 << 4) | 14] = 7
        for c in [11, 12] {
            t[(c << 4) | 11] = 1
            t[(c << 4) | 12] = 1
            t[(c << 4) | 2] = 8
        }
        return t
    }()

    @inline(__always)
    private static func allowsBreak<Unit: UnsignedInteger>(
        _ action: UInt8, units: UnsafeBufferPointer<Unit>, cBuf: UnsafeBufferPointer<UInt8>,
        i: Int, nextIdx: Int, n: Int, prevNonSP: UInt8, prevInNum: Bool, numClosed: Bool
    ) -> Bool {
        func lbClass(_ k: Int) -> UInt8 { k < n ? cBuf[Int(units[k])] : 255 }
        return switch action {
        case 2: prevNonSP != 2
        case 3: prevNonSP != 2 && lbClass(nextIdx + 1) == 13
        case 4, 6: !prevInNum
        case 5: !numClosed
        case 7: i > 0 && lbClass(i - 1) > 1
        case 8:
            lbClass(nextIdx + 1) != 13
                && !(lbClass(nextIdx + 1) == 8 && lbClass(nextIdx + 2) == 13)
        default: false
        }
    }
}
