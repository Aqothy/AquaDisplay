import CoreGraphics
import Foundation

extension PreparedText {
    static func isPurePrintableASCIIOrLF(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = bytes.baseAddress else { return true }
        let count = bytes.count
        var i = 0
        let (spVec, hiVec) = (SIMD16<UInt8>(repeating: 0x20), SIMD16<UInt8>(repeating: 0x7E))
        let (lfVec, crVec) = (SIMD16<UInt8>(repeating: 0x0A), SIMD16<UInt8>(repeating: 0x0D))
        while i + 16 <= count {
            let v = UnsafeRawPointer(base + i).loadUnaligned(as: SIMD16<UInt8>.self)
            if any((v .> hiVec) .| ((v .< spVec) .& (v .!= lfVec) .& (v .!= crVec))) {
                return false
            }
            i += 16
        }
        while i < count {
            let b = base[i]
            if b > 0x7E || (b < 0x20 && b != 0x0A && b != 0x0D) { return false }
            i += 1
        }
        return true
    }

    // Fused single-pass ASCII UAX #14 tokenizer, space-splitter, and width accumulator (zero intermediate array).
    static func preparePureASCIIParagraph<Unit: UnsignedInteger>(
        styled: StyledParagraph, range: Range<Int>, runSlice: Range<Int>, allRuns: [StyledRun],
        units: UnsafeBufferPointer<Unit>, fonts: RunFonts, fixedLineHeight: CGFloat?
    ) -> Paragraph {
        let n = units.count
        let origin = range.lowerBound
        var segmentMetrics = SegmentMetrics(defaultMetrics: fonts.defaultMetrics)
        var segs: [PreparedSegment] = []
        segs.reserveCapacity(max(8, n / 5))
        var runIdx = runSlice.lowerBound
        var tot: Double = 0
        var vis: Double = 0
        var visEnd = 0
        var segM = LineFontMetrics.zero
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
                    let kerned = hasKern ? StyledRun.kerningRange(ofRunAt: runIdx, in: allRuns) : 0..<0
                    let kerningEnd = min(n, kerned.upperBound - origin)
                    segM.formMax(runMetrics)
                    table.asciiWidths.withUnsafeBufferPointer { wBuf in
                        table.asciiKern.withUnsafeBufferPointer { kBuf in
                            while i < chunkEnd {
                                var u = Int(units[i])
                                var c = cBuf[u]
                                // Fast inner loop for contiguous AL (letter) runs: AL never breaks before any class.
                                if c == LineBreakClass.al && i + 1 < chunkEnd {
                                    lb = ASCIILBState(nonSPBefore: LineBreakClass.al)
                                    if hasKern {
                                        repeat {
                                            let next = Int(units[i + 1])
                                            tot +=
                                                Double(wBuf[u])
                                                + Double(kBuf[FontWidthTable.kernIndex(u, next)])
                                            i += 1
                                            u = next
                                            c = cBuf[u]
                                        } while c == LineBreakClass.al && i + 1 < chunkEnd
                                    } else {
                                        repeat {
                                            tot += Double(wBuf[u])
                                            i += 1
                                            u = Int(units[i])
                                            c = cBuf[u]
                                        } while c == LineBreakClass.al && i + 1 < chunkEnd
                                    }
                                    vis = tot
                                    visEnd = i
                                }

                                let nextIdx = i + 1
                                if c == LineBreakClass.lf {
                                    var breakEnd = nextIdx
                                    if u == 0x0D && nextIdx < n && units[nextIdx] == 0x0A {
                                        breakEnd = nextIdx + 1
                                        if nextIdx >= chunkEnd && runIdx + 1 < runSlice.upperBound {
                                            segM.formMax(
                                                fonts.tables[runIdx + 1 - runSlice.lowerBound]
                                                    .baseMetrics)
                                        }
                                    }
                                    segs.append(
                                        PreparedSegment(
                                            end: breakEnd, totalWidth: tot,
                                            visibleWidth: vis,
                                            metricsIndex: segmentMetrics.index(of: segM),
                                            isPrimaryOpp: true, isHardBreak: true))
                                    tot = 0
                                    vis = 0
                                    visEnd = breakEnd
                                    segM = breakEnd < chunkEnd ? runMetrics : .zero
                                    lb = ASCIILBState()
                                    i = breakEnd
                                    continue
                                }
                                var w = Double(wBuf[u])
                                if hasKern, nextIdx < kerningEnd {
                                    w += Double(kBuf[FontWidthTable.kernIndex(u, Int(units[nextIdx]))])
                                    if u == 0x3A, i > 0, kerned.contains(origin + i - 1) {
                                        w += Double(table.raisedColonShift(Int(units[i - 1]), Int(units[nextIdx])))
                                    }
                                }
                                tot += w
                                if c != LineBreakClass.sp {
                                    vis = tot
                                    visEnd = nextIdx
                                }

                                let (prevNonSP, prevInNum) = lb.advance(c)
                                let nc = nextIdx < n ? cBuf[Int(units[nextIdx])] : LineBreakClass.end
                                // LF and SP never take a break before them (LB6, LB7).
                                if nc == LineBreakClass.lf || nc == LineBreakClass.sp {
                                    i = nextIdx
                                    continue
                                }
                                let action =
                                    nc == LineBreakClass.end ? BreakAction.always : pBuf[Self.pairIndex(c, nc)]
                                let allow =
                                    action == BreakAction.always
                                    || (action != BreakAction.never
                                        && Self.allowsBreak(
                                            action, units: units, cBuf: cBuf, i: i,
                                            nextIdx: nextIdx, n: n, prevNonSP: prevNonSP,
                                            prevInNum: prevInNum, numClosed: lb.numClosed))
                                if allow || c == LineBreakClass.sp {
                                    segs.append(
                                        PreparedSegment(
                                            end: nextIdx, totalWidth: tot,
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

        return Paragraph(
            styled: styled, range: range, runSlice: runSlice, isRTL: false,
            defaultMetrics: segmentMetrics.defaultMetrics, extraMetrics: segmentMetrics.extras,
            content: .segments(segs), isPureASCII: true,
            hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: false,
            overhang: fonts.overhang(hasTallGlyphs: false, fixedLineHeight: fixedLineHeight))
    }

    // MARK: - UAX #14 ASCII Line-Break Tables

    /// The UAX #14 line-breaking classes of ASCII characters (https://www.unicode.org/reports/tr14/),
    /// as bytes for table lookups.
    private enum LineBreakClass {
        /// Line feed: a mandatory break after it (BK/LF).
        static let lf: UInt8 = 0
        static let sp: UInt8 = 1
        /// Opening punctuation: `(` `[` `{`.
        static let op: UInt8 = 2
        /// Closing parentheses: `)` `]`.
        static let cp: UInt8 = 3
        /// Closing punctuation: `}`.
        static let cl: UInt8 = 4
        /// Quotation: `"` `'`.
        static let qu: UInt8 = 5
        /// Exclamation and interrogation: `!` `?`.
        static let ex: UInt8 = 6
        /// Symbols allowing a break after: `/`.
        static let sy: UInt8 = 7
        /// Infix numeric separators: `,` `.` `:` `;`.
        static let `is`: UInt8 = 8
        /// Hyphen: `-`.
        static let hy: UInt8 = 9
        /// Break after: `|`.
        static let ba: UInt8 = 10
        /// Prefix numeric: `$` `+` `\`.
        static let pr: UInt8 = 11
        /// Postfix numeric: `%`.
        static let po: UInt8 = 12
        /// Digits.
        static let nu: UInt8 = 13
        /// Alphabetic, and every other printable ASCII character.
        static let al: UInt8 = 14
        /// Past the end of the text.
        static let end: UInt8 = 255
    }

    /// Whether a break is allowed between two classes, from ``asciiPairAction``. The conditional
    /// actions are settled by ``allowsBreak(_:units:cBuf:i:nextIdx:n:prevNonSP:prevInNum:numClosed:)``.
    private enum BreakAction {
        static let never: UInt8 = 0
        static let always: UInt8 = 1
        /// After spaces, unless they follow OP (LB14, LB18).
        static let afterSpaces: UInt8 = 2
        /// Spaces before IS: only when a digit follows the IS (LB15c, LB15d).
        static let afterSpacesBeforeNumericIS: UInt8 = 3
        /// After SY, unless inside a number (LB25).
        static let afterSY: UInt8 = 4
        /// CL or CP before PR or PO, unless they close a number (LB25).
        static let closingBeforeAffix: UInt8 = 5
        /// After IS, unless inside a number (LB25).
        static let afterIS: UInt8 = 6
        /// HY before AL, unless the hyphen starts a word (LB20a).
        static let hyphenBeforeLetter: UInt8 = 7
        /// PR or PO before OP, unless a number follows (LB25).
        static let affixBeforeOpening: UInt8 = 8
    }

    private struct ASCIILBState {
        var nonSPBefore = LineBreakClass.end
        var inNumeric = false
        var numClosed = false

        @inline(__always) mutating func advance(_ c: UInt8) -> (prevNonSP: UInt8, prevInNum: Bool) {
            let (prevNonSP, prevInNum) = (nonSPBefore, inNumeric)
            if c != LineBreakClass.sp { nonSPBefore = c }
            inNumeric = c == LineBreakClass.nu || ((c == LineBreakClass.sy || c == LineBreakClass.is) && prevInNum)
            numClosed = (c == LineBreakClass.cp || c == LineBreakClass.cl) && prevInNum
            return (prevNonSP, prevInNum)
        }
    }

    private static let asciiLBClass: [UInt8] = {
        var t = [UInt8](repeating: LineBreakClass.al, count: FontWidthTable.asciiCount)
        func assign(_ characters: String, _ lineBreakClass: UInt8) {
            for c in characters.utf8 { t[Int(c)] = lineBreakClass }
        }
        assign("\n\r", LineBreakClass.lf)
        assign(" ", LineBreakClass.sp)
        assign("([{", LineBreakClass.op)
        assign(")]", LineBreakClass.cp)
        assign("}", LineBreakClass.cl)
        assign("\"'", LineBreakClass.qu)
        assign("!?", LineBreakClass.ex)
        assign("/", LineBreakClass.sy)
        assign(",.:;", LineBreakClass.is)
        assign("-", LineBreakClass.hy)
        assign("|", LineBreakClass.ba)
        assign("$+\\", LineBreakClass.pr)
        assign("%", LineBreakClass.po)
        assign("0123456789", LineBreakClass.nu)
        return t
    }()

    /// The classes fit in 4 bits, so a pair indexes a 16 x 16 table.
    @inline(__always) private static func pairIndex(_ before: UInt8, _ after: UInt8) -> Int {
        Int(before) << 4 | Int(after)
    }

    /// ``BreakAction`` for each pair of classes, indexed by ``pairIndex(_:_:)``.
    private static let asciiPairAction: [UInt8] = {
        typealias Class = LineBreakClass
        var t = [UInt8](repeating: BreakAction.never, count: 256)
        func set(_ before: [UInt8], _ after: [UInt8], _ action: UInt8) {
            for b in before { for a in after { t[pairIndex(b, a)] = action } }
        }
        let afterSpace = [Class.op, Class.qu, Class.is, Class.hy, Class.ba, Class.pr, Class.po, Class.nu, Class.al]
        set([Class.sp], afterSpace.filter { $0 != Class.is }, BreakAction.afterSpaces)
        set([Class.sp], [Class.is], BreakAction.afterSpacesBeforeNumericIS)
        set([Class.ex, Class.ba], [Class.op, Class.pr, Class.po, Class.nu, Class.al], BreakAction.always)
        set([Class.sy], [Class.op, Class.al], BreakAction.always)
        set([Class.sy], [Class.pr, Class.po, Class.nu], BreakAction.afterSY)
        set([Class.cl], [Class.op, Class.nu, Class.al], BreakAction.always)
        set([Class.cl, Class.cp], [Class.pr, Class.po], BreakAction.closingBeforeAffix)
        set([Class.is], [Class.pr, Class.po], BreakAction.afterIS)
        set([Class.cp, Class.is], [Class.op], BreakAction.always)
        set([Class.hy], [Class.op, Class.pr, Class.po], BreakAction.always)
        set([Class.hy], [Class.al], BreakAction.hyphenBeforeLetter)
        set([Class.pr, Class.po], [Class.pr, Class.po], BreakAction.always)
        set([Class.pr, Class.po], [Class.op], BreakAction.affixBeforeOpening)
        return t
    }()

    @inline(__always)
    private static func allowsBreak<Unit: UnsignedInteger>(
        _ action: UInt8, units: UnsafeBufferPointer<Unit>, cBuf: UnsafeBufferPointer<UInt8>,
        i: Int, nextIdx: Int, n: Int, prevNonSP: UInt8, prevInNum: Bool, numClosed: Bool
    ) -> Bool {
        func lbClass(_ k: Int) -> UInt8 { k < n ? cBuf[Int(units[k])] : LineBreakClass.end }
        return switch action {
        case BreakAction.afterSpaces: prevNonSP != LineBreakClass.op
        case BreakAction.afterSpacesBeforeNumericIS:
            prevNonSP != LineBreakClass.op && lbClass(nextIdx + 1) == LineBreakClass.nu
        case BreakAction.afterSY, BreakAction.afterIS: !prevInNum
        case BreakAction.closingBeforeAffix: !numClosed
        // Not after LF or SP.
        case BreakAction.hyphenBeforeLetter: i > 0 && lbClass(i - 1) > LineBreakClass.sp
        case BreakAction.affixBeforeOpening:
            lbClass(nextIdx + 1) != LineBreakClass.nu
                && !(lbClass(nextIdx + 1) == LineBreakClass.is && lbClass(nextIdx + 2) == LineBreakClass.nu)
        default: false
        }
    }
}
