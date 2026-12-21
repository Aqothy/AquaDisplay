import AppKit
import CoreGraphics
import Foundation

@testable import AquaDisplay
@testable import AquaText

@MainActor func runDeepBench() async {
    var sink = 0
    let bodyFont = TextFont.system(size: 15)
    let boldFont = TextFont(font: NSFont.boldSystemFont(ofSize: 15))
    let codeFont = TextFont.monospaced(size: 13)

    // 1. LineFitter: 500 KB ASCII paragraph with 1 overwide URL, live resize across 20 widths
    do {
        let url = "https://example.com/" + String(repeating: "a", count: 200)
        let text = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 11_000) + url
        let prepared = PreparedText(StyledText(text, font: bodyFont))
        measure("fit 500KB ASCII + 1 URL (20 widths)", iterations: 1, rounds: 9) {
            for w in 0..<20 {
                sink &+= prepared.fit(width: CGFloat(300 + w * 10)).lines.count
            }
        }
    }

    // 2. LineFitter: 80 KB multi-line BiDi paragraph with \n, live resize across 20 widths
    do {
        let line = "مرحبا بالعالم Hello world 12345 تجربة نص عربي طويل\n"
        let text = String(repeating: line, count: 1_500)
        let prepared = PreparedText(StyledText(text, font: bodyFont))
        measure("fit 80KB BiDi multi-line (20 widths)", iterations: 1, rounds: 9) {
            for w in 0..<20 {
                sink &+= prepared.fit(width: CGFloat(300 + w * 10)).lines.count
            }
        }
    }

    // 3. PreparedText(previous:): batch append 300 paragraphs onto 500 KB non-ASCII doc
    do {
        var paras: [StyledParagraph] = [StyledParagraph(start: 0)]
        var chunks: [String] = ["“Intro” smart quote paragraph.\n"]
        chunks.reserveCapacity(6_001)
        for i in 1..<6_000 {
            chunks.append("Paragraph \(i) with ordinary prose text for streaming benchmark.\n")
        }
        let prefix = chunks.joined()
        let prefixNS = prefix as NSString
        for i in 0..<prefixNS.length where prefixNS.character(at: i) == 0x0A {
            if i + 1 < prefixNS.length { paras.append(StyledParagraph(start: i + 1)) }
        }
        var base = StyledText(prefix, font: bodyFont)
        base.paragraphs = paras
        let initial = PreparedText(base)

        var grown = base
        var grownParas = paras
        var offset = prefixNS.length
        for i in 0..<300 {
            let chunk = "Appended paragraph \(i) with “quotes” and café text.\n"
            grownParas.append(StyledParagraph(start: offset))
            grown.append(chunk, font: bodyFont)
            offset += chunk.utf16.count
        }
        grown.paragraphs = grownParas

        measure("PreparedText(prev:) +300 paras on 500KB", iterations: 1, rounds: 9) {
            sink &+= PreparedText(grown, previous: initial).paragraphs.count
        }
    }

    // 4. PreparedText: 500 KB multi-run ASCII prose (alternating fonts)
    do {
        var styled = StyledText()
        for i in 0..<4_000 {
            styled.append("word\(i) plain text here ", font: bodyFont)
            styled.append("bold\(i) ", font: boldFont)
        }
        measure("PreparedText 500KB multi-run ASCII", iterations: 3, rounds: 9) {
            sink &+= PreparedText(styled).paragraphs.count
        }
    }

    // 5. ParagraphMeasurer + FontWidthTable.sparseWords: cold & post-saturation sparse non-ASCII
    do {
        let freshFont = TextFont(font: CTFontCreateWithName("Helvetica" as CFString, 15.5, nil))
        var warmup = StyledText()
        for i in 0..<600 {
            warmup.append("word café\(i) naïve\(i) ", font: freshFont)
        }
        // First 200 sparse paragraphs (mostly misses -> exercises flushSparseBatch)
        let batchA: [StyledText] = (0..<200).map { i in
            StyledText(
                "Response \(i): “smart” — café\(i % 40) résumé\(i % 40) naïve\(i % 40) plain ASCII words follow here.",
                font: freshFont)
        }
        // Post-saturation vocabulary (all new words beyond 512)
        let batchB: [StyledText] = (0..<200).map { i in
            StyledText(
                "Later \(i): “quoted” — über\(i % 40) façade\(i % 40) jalapeño\(i % 40) plain ASCII words follow here.",
                font: freshFont)
        }
        measure("sparse non-ASCII 200 paras (cold batch)", iterations: 1, rounds: 7) {
            for s in batchA { sink &+= PreparedText(s).paragraphs.count }
        }
        // Saturate cache with >512 unique words
        sink &+= PreparedText(warmup).paragraphs.count
        measure("sparse non-ASCII 200 paras (post-sat)", iterations: 1, rounds: 7) {
            for s in batchB { sink &+= PreparedText(s).paragraphs.count }
        }
    }

    // 6. TextLayout: tabbed fastASCIIByteRange hit-test & caretX on 256 KB lines
    do {
        let wideTabbed = "\t\t" + String(repeating: "abcdef0123456789", count: 16_384)
        let tabLayout = PreparedText(code: wideTabbed, font: codeFont, tabInterval: 32).fit(width: .infinity)
        let tsv = String(repeating: "col\tval12345678\t", count: 16_384)
        let tsvLayout = PreparedText(code: tsv, font: codeFont, tabInterval: 32).fit(width: .infinity)
        measure("hitTest+caret 256KB tab-indented @50k", iterations: 100, rounds: 9) {
            sink &+= tabLayout.offset(closestTo: CGPoint(x: 400_000, y: 8))
            sink &+= Int(tabLayout.caretRect(for: 50_000)?.minX ?? 0)
        }
        measure("hitTest+caret 256KB TSV @50k", iterations: 100, rounds: 9) {
            sink &+= tsvLayout.offset(closestTo: CGPoint(x: 400_000, y: 8))
            sink &+= Int(tsvLayout.caretRect(for: 50_000)?.minX ?? 0)
        }
    }

    // 7. StyledText.setTabInterval, TextDiff 5k runs, StyledText(attributedString:) plain
    do {
        var styled = StyledText()
        var ranges: [NSRange] = []
        for i in 0..<2_000 {
            let start = styled.length
            styled.append("run\(i) ", font: i % 2 == 0 ? bodyFont : boldFont)
            if i % 4 == 0 {
                ranges.append(NSRange(location: start, length: styled.length - start))
            }
        }
        measure("StyledText.setTabInterval 500x on 2k", iterations: 5, rounds: 9) {
            var copy = styled
            for r in ranges { copy.setTabInterval(32, in: r) }
            sink &+= copy.runs.count
        }

        var grown = styled
        grown.append(" tail", font: bodyFont)
        let l1 = PreparedText(styled).fit(width: 600)
        let l2 = PreparedText(grown, previous: l1.prepared).fit(width: 600)
        measure("TextDiff.unchangedHeight 2k runs", iterations: 200, rounds: 9) {
            sink &+= Int(TextDiff.unchangedHeight(l1, l2))
        }

        let plainAttr = NSMutableAttributedString()
        for i in 0..<500 {
            plainAttr.append(
                NSAttributedString(
                    string: "Line \(i) with ordinary styled text without paragraph style.\n",
                    attributes: [.foregroundColor: i % 2 == 0 ? NSColor.labelColor : NSColor.secondaryLabelColor]))
        }
        measure("StyledText(attr:) 500 lines no paraStyle", iterations: 20, rounds: 9) {
            sink &+= StyledText(attributedString: plainAttr, defaultFont: bodyFont).runs.count
        }
    }

    // 8. DisplayController.selectCurrentGroup() on 10k items
    do {
        struct GroupedRow: SelectableDisplayItem, Equatable, Sendable {
            let id: String
            let groupID: String
            let text: String
            var selectionGroupID: String? { groupID }
            var isSelectable: Bool { true }
            func isContentEqual(to other: any DisplayItem) -> Bool { (other as? GroupedRow) == self }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 40)
            }
            func prepare(for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?)
                -> any DisplayPreparedItem
            { EmptyPreparedItem(width: constraint.width, height: 40) }
            func selectableUTF16Length(context: DisplayContext) -> Int? { text.utf16.count }
            func selectableText(context: DisplayContext) -> String? { text }
        }
        let rows: [any DisplayItem] = (0..<10_000).map {
            GroupedRow(id: "g\($0)", groupID: "grp\($0 / 20)", text: "Row \($0) content")
        }
        let c = controller(rows)
        let midPos = TextPosition(itemID: "g5005", offset: 2)
        measure("selectCurrentGroup 10k items", iterations: 100, rounds: 9) {
            c.setSelection(DisplaySelection(anchor: midPos, focus: midPos))
            c.selectCurrentGroup()
            sink &+= c.selection == nil ? 0 : 1
        }
    }

    // 9. DisplayController 15k ListLayout backfill main-thread CPU (tests O(N^2/64) wave rescan)
    do {
        var cpuSamples: [Double] = []
        var wallSamples: [Double] = []
        for _ in 0..<3 {
            let c = DisplayController(
                configuration: DisplayConfiguration(
                    scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
            let items: [any DisplayItem] = (0..<15_000).map {
                TextItem(id: "b\($0)", text: "Row \($0): short text here")
            }
            c.setItems(items)
            let host = BenchHost(width: 640, height: 480)
            c.attach(host)
            while c.isAwaitingInitialAlignment {
                host.frame(c)
                try? await Task.sleep(for: .milliseconds(1))
            }
            let start = ContinuousClock.now
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            var quiet = 0
            while quiet < 3 {
                if c.hasPendingInboxDrain { c.frameDidTick() }
                var idle = false
                if case .idle = c.backfill {
                    idle = c.layoutInbox.state.withLock { $0.items.isEmpty }
                        && !c.hasPendingInboxDrain
                }
                quiet = idle ? quiet + 1 : 0
                try? await Task.sleep(for: .milliseconds(1))
            }
            let cpuUs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e3
            let elapsed = ContinuousClock.now - start
            wallSamples.append(
                Double(elapsed.components.seconds) * 1e6
                    + Double(elapsed.components.attoseconds) / 1e12)
            cpuSamples.append(cpuUs)
            c.detach(host)
        }
        cpuSamples.sort()
        wallSamples.sort()
        print(
            String(
                format: "%-44@ %10.3f us  (min %.3f)",
                "backfill 15k ListLayout main-thread CPU" as NSString,
                cpuSamples[cpuSamples.count / 2], cpuSamples[0]))
        print(
            String(
                format: "%-44@ %10.3f us  (min %.3f)",
                "backfill 15k ListLayout settle wall" as NSString,
                wallSamples[wallSamples.count / 2], wallSamples[0]))
    }

    // 10. DisplayController: 300 offscreen tail updateItems while scrolled to top on DisplayDocumentView
    do {
        let c = DisplayController(
            configuration: DisplayConfiguration(
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
        let items: [any DisplayItem] = (0..<3_000).map {
            TextItem(id: "u\($0)", text: "Row \($0): " + String(repeating: "word ", count: 15))
        }
        c.setItems(items)
        let size = NSSize(width: 640, height: 480)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
        let document = DisplayDocumentView(controller: c)
        scrollView.documentView = document
        window.contentView = scrollView
        window.layoutIfNeeded()
        while c.isAwaitingInitialAlignment {
            try? await Task.sleep(for: .milliseconds(1))
        }
        var text = "Tail streaming message"
        measure("300 offscreen tail updateItems (docView)", iterations: 1, rounds: 7) {
            for tick in 0..<300 {
                text += " t\(tick)"
                c.updateItems([(2999, TextItem(id: "u2999", text: text))])
            }
            sink &+= document.subviews.count
        }
        withExtendedLifetime(window) {}
    }

    // 11. DisplayItemMounter.showSelection with active selection + 64 shift-log edits
    do {
        let host = BenchHost(width: 640, height: 900)
        let c = DisplayController(
            configuration: DisplayConfiguration(
                laysOutItems: false,
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
        let items: [any DisplayItem] = (0..<2_000).map {
            TextItem(id: "m\($0)", text: "Mounted row \($0) selectable text.")
        }
        c.setItems(items)
        c.attach(host)
        for i in 0..<64 {
            c.replaceItems((1000 + i)..<(1000 + i), with: [TextItem(id: "ins\(i)", text: "Inserted \(i)")])
        }
        host.isContentVisible = true
        c.ensureVisibleItemsReady(in: host.visibleRect)
        host.mounter.place(
            c, visible: host.visibleRect, documentWidth: 640, appearance: c.appearance, scale: 2,
            showsContent: true)
        c.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "m2", offset: 3),
                focus: TextPosition(itemID: "m18", offset: 12)))
        measure("mounter.showSelection (64 edits)", iterations: 500, rounds: 9) {
            host.mounter.showSelection(c)
            sink &+= 1
        }
        c.detach(host)
    }

    if sink == 42 { print(sink) }
}
