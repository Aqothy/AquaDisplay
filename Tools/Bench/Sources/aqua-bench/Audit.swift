import AppKit
import CoreGraphics
import Foundation

@testable import AquaDisplay
@testable import AquaText

@MainActor func runAudit() async {
    var sink = 0
    let bodyFont = TextFont.system(size: 15)
    let codeFont = TextFont.monospaced(size: 13)
    let colors = DisplayAppearance.fallback.colors

    // 1. DisplayDocumentView backfill Main-Thread CPU & settle time (ListLayout 3k)
    do {
        var wallSamples: [Double] = []
        var cpuSamples: [Double] = []
        var totalPlacements = 0
        for _ in 0..<5 {
            let controller = DisplayController(
                configuration: DisplayConfiguration(
                    scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
            let items: [any DisplayItem] = (0..<3_000).map {
                TextItem(id: "r\($0)", text: "Row \($0): " + String(repeating: "word ", count: 12 + ($0 % 20)))
            }
            controller.setItems(items)
            let size = NSSize(width: 640, height: 480)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
            let document = DisplayDocumentView(controller: controller)
            scrollView.documentView = document
            window.contentView = scrollView
            window.layoutIfNeeded()
            while controller.isAwaitingInitialAlignment {
                try? await Task.sleep(for: .milliseconds(1))
            }
            let start = ContinuousClock.now
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            var quiet = 0
            while quiet < 3 {
                if controller.hasPendingInboxDrain { controller.frameDidTick() }
                var idle = false
                if case .idle = controller.backfill {
                    idle = controller.layoutInbox.state.withLock { $0.items.isEmpty }
                        && !controller.hasPendingInboxDrain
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
            withExtendedLifetime(window) { totalPlacements &+= document.subviews.count }
        }
        wallSamples.sort()
        cpuSamples.sort()
        print(
            String(
                format: "%-44@ %10.3f us  (min %.3f)",
                "backfill 3k ListLayout main-thread CPU" as NSString,
                cpuSamples[cpuSamples.count / 2], cpuSamples[0]))
        print(
            String(
                format: "%-44@ %10.3f us  (min %.3f)",
                "backfill 3k ListLayout settle wall" as NSString,
                wallSamples[wallSamples.count / 2], wallSamples[0]))
        sink &+= totalPlacements
    }

    // 2. DisplayDocumentView WaterfallLayout(4) 3k backfill Main-Thread CPU & settle time
    do {
        var wallSamples: [Double] = []
        var cpuSamples: [Double] = []
        for _ in 0..<5 {
            let controller = DisplayController(
                configuration: DisplayConfiguration(
                    layout: WaterfallLayout(columns: .fixed(4)),
                    scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
            let items: [any DisplayItem] = (0..<3_000).map {
                TextItem(id: "w\($0)", text: "Card \($0): " + String(repeating: "word ", count: 10 + ($0 % 25)))
            }
            controller.setItems(items)
            let size = NSSize(width: 900, height: 600)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
            let document = DisplayDocumentView(controller: controller)
            scrollView.documentView = document
            window.contentView = scrollView
            window.layoutIfNeeded()
            while controller.isAwaitingInitialAlignment {
                try? await Task.sleep(for: .milliseconds(1))
            }
            let start = ContinuousClock.now
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            var quiet = 0
            while quiet < 3 {
                if controller.hasPendingInboxDrain { controller.frameDidTick() }
                var idle = false
                if case .idle = controller.backfill {
                    idle = controller.layoutInbox.state.withLock { $0.items.isEmpty }
                        && !controller.hasPendingInboxDrain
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
            withExtendedLifetime(window) { sink &+= document.subviews.count }
        }
        wallSamples.sort()
        cpuSamples.sort()
        print(
            String(
                format: "%-44@ %10.3f us  (min %.3f)",
                "backfill 3k Waterfall(4) main-thread CPU" as NSString,
                cpuSamples[cpuSamples.count / 2], cpuSamples[0]))
        print(
            String(
                format: "%-44@ %10.3f us  (min %.3f)",
                "backfill 3k Waterfall(4) settle wall" as NSString,
                wallSamples[wallSamples.count / 2], wallSamples[0]))
    }

    // 3. PreparedText(previous:) 500 KB non-ASCII real streaming appends (20 fresh ticks)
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
        let tailParas = paras + [StyledParagraph(start: prefixNS.length)]
        var base = StyledText(prefix + "tail", font: bodyFont)
        base.paragraphs = tailParas
        let initial = PreparedText(base)
        measure("PreparedText(previous:) 500KB stream x20", iterations: 1, rounds: 9) {
            var prev = initial
            var styled = base
            for tick in 0..<20 {
                styled.append(" token\(tick)", font: bodyFont)
                prev = PreparedText(styled, previous: prev)
            }
            sink &+= prev.paragraphs.count
        }
    }

    // 4. Tabbed colored code band (40 lines, tabInterval: 32) + wide 256 KB tabbed tile draw
    do {
        var lines: [String] = []
        var spans: [TextColorSpan] = []
        var offset = 0
        for i in 0..<40 {
            let line = "\t\tlet val\(i) = compute(alpha: \(i), beta: \"text_\(i)\")\t// note \(i)\n"
            lines.append(line)
            let len = line.utf16.count
            spans.append(TextColorSpan(range: (offset + 2)..<(offset + 5), color: .secondary))
            spans.append(TextColorSpan(range: (offset + 14)..<(offset + 21), color: .secondary))
            spans.append(TextColorSpan(range: (offset + len - 10)..<(offset + len - 1), color: .secondary))
            offset += len
        }
        let codeLayout = PreparedText(
            code: lines.joined(), font: codeFont, tabInterval: 32, colorSpans: spans
        ).fit(width: .infinity)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil, width: 768, height: 512, bitsPerComponent: 8, bytesPerRow: 768 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        ctx.translateBy(x: 0, y: 512)
        ctx.scaleBy(x: 1, y: -1)
        let bandClip = CGRect(x: 0, y: 0, width: 768, height: 512)
        measure("draw 40-line tabbed colored code band", iterations: 40, rounds: 9) {
            TextRenderer.draw(codeLayout, at: .zero, clip: bandClip, colors: colors, in: ctx)
            sink &+= 1
        }

        let wideTabbed = "\t\t" + String(repeating: "abcdef0123456789", count: 16_384)
        let wideLayout = PreparedText(code: wideTabbed, font: codeFont, tabInterval: 32).fit(
            width: .infinity)
        let wideClip = CGRect(x: 50_000, y: 0, width: 768, height: 64)
        measure("draw 256KB tab-indented tile @50k", iterations: 30, rounds: 9) {
            TextRenderer.draw(wideLayout, at: .zero, clip: wideClip, colors: colors, in: ctx)
            sink &+= 1
        }

        let wideTSV = String(repeating: "colval12\t", count: 28_000)
        let tsvLayout = PreparedText(code: wideTSV, font: codeFont, tabInterval: 32).fit(
            width: .infinity)
        measure("draw 256KB TSV tile @50k", iterations: 30, rounds: 9) {
            TextRenderer.draw(tsvLayout, at: .zero, clip: wideClip, colors: colors, in: ctx)
            sink &+= 1
        }
    }

    // 5. Cocoa-backed bridged NSString PreparedText(code:) 1,000 non-ASCII lines + multi-run overwide ASCII
    do {
        let raw = (0..<1_000).map { "let item\($0) = \"日本語コメント\($0)\"" }.joined(separator: "\n")
        let units = Array(raw.utf16)
        let bridged = NSString(characters: units, length: units.count) as String
        measure("PreparedText(code:) 1k Cocoa NSString", iterations: 3, rounds: 5) {
            sink &+= PreparedText(code: bridged, font: codeFont, tabInterval: 32).codeLines?.count ?? 0
        }

        var multiRun = StyledText()
        for i in 0..<5_000 {
            multiRun.append(
                "abcdefghij1234", font: bodyFont,
                style: TextRunStyle(color: i.isMultiple(of: 2) ? .primary : .secondary))
        }
        let preparedMulti = PreparedText(multiRun)
        measure("fit 70KB overwide ASCII (5k runs)", iterations: 10, rounds: 9) {
            sink &+= preparedMulti.fit(width: 350).lines.count
        }
    }

    // 6. Selection cliffs: selectionAnchorRect + far-apart updateItems under selectAll
    do {
        let c = controller([])
        let items = (0..<3_000).map {
            TextItem(id: "s\($0)", text: "Line \($0) with selectable words.") as any DisplayItem
        }
        c.setItems(items)
        for (i, item) in items.enumerated() {
            let key = c.currentKey(forItemAt: i)
            c.storePreparedItem(
                PreparedEntry(
                    itemID: item.id, key: key,
                    content: item.prepare(for: key.constraint, context: c.context, previous: nil)))
        }
        c.selectAll()
        let document = DisplayDocumentView(controller: c)
        measure("selectionAnchorRect 3k cached", iterations: 200, rounds: 9) {
            if !document.selectionAnchorRect.isNull { sink &+= 1 }
        }
        var toggle = 0
        measure("updateItems far-apart (0, 2999) selectAll", iterations: 50, rounds: 9) {
            toggle += 1
            c.updateItems([
                (0, TextItem(id: "s0", text: "Line 0 updated \(toggle)")),
                (2_999, TextItem(id: "s2999", text: "Line 2999 updated \(toggle)")),
            ])
            sink &+= toggle
        }
    }

    if sink == -1 { print(sink) }
}
