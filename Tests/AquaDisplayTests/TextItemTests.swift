import AquaText
import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaDisplay

@MainActor
struct TextItemTests {
    private static func renderPixels(
        _ prepared: any DisplayPreparedItem, appearance: DisplayAppearance
    ) throws -> [UInt8] {
        let width = max(1, Int(ceil(prepared.size.width)))
        let height = max(1, Int(ceil(prepared.size.height)))
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        prepared.draw(
            in: ctx, clip: CGRect(origin: .zero, size: prepared.size),
            displayContext: DisplayContext(appearance: appearance))
        guard let data = ctx.data else { return [] }
        return Array(
            UnsafeBufferPointer(
                start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    @Test func textItemReusesPreparedTextOnResizeAndPreservesUnchangedHeightOnStream() throws {
        let body = String(repeating: "Turnkey text item for 120 fps AquaDisplay feeds. ", count: 16)
        let item = TextItem(
            id: "t1",
            text: body,
            insets: DisplayEdgeInsets(all: 12),
            backgroundColor: .secondary,
            cornerRadius: 10,
            borderWidth: 1,
            borderColor: .tertiary)
        let ctx = DisplayContext(appearance: .testAppearance)

        let wide = try #require(
            item.prepare(for: DisplaySizeConstraint(width: 480), context: ctx, previous: nil)
                as? TextItem.Prepared)
        let narrow = try #require(
            item.prepare(
                for: DisplaySizeConstraint(width: 240), context: ctx, previous: .resized(wide))
                as? TextItem.Prepared)

        #expect(narrow.layout.prepared === wide.layout.prepared)
        #expect(narrow.size.height > wide.size.height)
        #expect(narrow.backgroundShape?.frame == CGRect(origin: .zero, size: narrow.size))
        #expect(narrow.backgroundShape?.cornerRadius == 10)
        #expect(narrow.backgroundShape?.borderWidth == 1)
        #expect(narrow.unchangedHeight(from: narrow) == .infinity)

        let grownItem = TextItem(
            id: "t1",
            text: body + "Appended streaming sentence.",
            insets: DisplayEdgeInsets(all: 12),
            backgroundColor: .secondary,
            cornerRadius: 10,
            borderWidth: 1,
            borderColor: .tertiary)
        let grown = try #require(
            grownItem.prepare(
                for: DisplaySizeConstraint(width: 480), context: ctx, previous: .updated(wide))
                as? TextItem.Prepared)
        #expect(grown.layout.string == grownItem.content.text)
        #expect(grown.unchangedHeight(from: wide) > wide.size.height - 60)
    }

    @Test func textItemStreamsMultiParagraphTextIncrementallyAcrossUpdates() async throws {
        let ctx = DisplayContext(appearance: .testAppearance)
        let leading = (0..<20).map { "Line \($0): 流式渲染测试 café مرحبا 🚀" }.joined(separator: "\n")
        let initial = TextItem(id: "stream", text: leading + "\nTail start")
        let grown = TextItem(id: "stream", text: leading + "\nTail start and more streamed text")

        let first = try #require(
            initial.prepare(for: DisplaySizeConstraint(width: 360), context: ctx, previous: nil)
                as? TextItem.Prepared)
        let incremental = try #require(
            grown.prepare(
                for: DisplaySizeConstraint(width: 360), context: ctx, previous: .updated(first))
                as? TextItem.Prepared)
        let fresh = try #require(
            grown.prepare(for: DisplaySizeConstraint(width: 360), context: ctx, previous: nil)
                as? TextItem.Prepared)

        #expect(first.layout.prepared.paragraphs.count == 21)
        #expect(incremental.layout.prepared.paragraphs.count == 21)
        #expect(incremental.size == fresh.size)
        #expect(incremental.layout.lines == fresh.layout.lines)
        #expect(incremental.layout.string == grown.content.text)
        #expect(incremental.unchangedHeight(from: first) > 0)
        // Verify controller passes `.updated` when content changes under the same theme.
        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 360, height: 600)))
        controller.setItems([initial])
        controller.attach(host)
        let deadline = ContinuousClock.now + .seconds(60)
        while !host.isContentVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.isContentVisible)
        controller.updateItems([(0, grown)])
        let req = controller.prepareRequest(forItemAt: 0)
        if case .updated(let prev as TextItem.Prepared) = req.previous {
            #expect(prev.layout.string == initial.content.text)
        } else {
            Issue.record("Expected .updated previous prepared item after content change")
        }
        controller.ensureVisibleItemsReady(in: CGRect(x: 0, y: 0, width: 360, height: 600))
        let updated = try #require(controller.preparedEntry(forItemID: "stream")?.content as? TextItem.Prepared)
        #expect(updated.layout.string == grown.content.text)
        #expect(updated.size == fresh.size)

        // Hanging indent (`firstLineIndent == 0, headIndent > 0`) must stay indented after `\n`.
        var hanging = StyledText("First line\nSecond line", font: .system(size: 15))
        hanging.paragraphs = [StyledParagraph(start: 0, firstLineIndent: 0, headIndent: 24)]
        let hangingPrepared = try #require(
            TextItem(id: "hang", styledText: hanging)
                .prepare(for: DisplaySizeConstraint(width: 300), context: ctx, previous: nil)
                as? TextItem.Prepared)
        #expect(hangingPrepared.layout.lines.count == 2)
        #expect(hangingPrepared.layout.lines[0].x == 0)
        #expect(hangingPrepared.layout.lines[1].x == 24)
    }

    @Test func textItemAdaptsToLightAndDarkAppearanceWithoutRepreparing() throws {
        let item = TextItem(id: "theme", text: "Adaptive text", insets: DisplayEdgeInsets(all: 6))
        let light = DisplayAppearance(
            isDark: false,
            selectionColor: CGColor(gray: 0.7, alpha: 1),
            inactiveSelectionColor: CGColor(gray: 0.8, alpha: 1),
            colors: TextColorMap(
                primary: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1),
                secondary: CGColor(gray: 0.5, alpha: 1),
                tertiary: CGColor(gray: 0.7, alpha: 1),
                isDark: false))
        let dark = DisplayAppearance(
            isDark: true,
            selectionColor: CGColor(gray: 0.3, alpha: 1),
            inactiveSelectionColor: CGColor(gray: 0.2, alpha: 1),
            colors: TextColorMap(
                primary: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
                secondary: CGColor(gray: 0.6, alpha: 1),
                tertiary: CGColor(gray: 0.4, alpha: 1),
                isDark: true))

        let prepared = item.prepare(
            for: DisplaySizeConstraint(width: 240), context: DisplayContext(appearance: light),
            previous: nil)

        let lightPixels = try Self.renderPixels(prepared, appearance: light)
        let darkPixels = try Self.renderPixels(prepared, appearance: dark)
        #expect(lightPixels.contains { $0 != 0 })
        #expect(darkPixels.contains { $0 != 0 })
        #expect(lightPixels != darkPixels)

        // Verify dark pixels contain white RGB channels while light pixels remain black RGB channels.
        var sawDarkWhite = false
        var sawLightBlackAlpha = false
        for i in stride(from: 0, to: darkPixels.count, by: 4) {
            if darkPixels[i + 3] > 200 && darkPixels[i] > 200 { sawDarkWhite = true }
            if lightPixels[i + 3] > 200 && lightPixels[i] == 0 { sawLightBlackAlpha = true }
        }
        #expect(sawDarkWhite)
        #expect(sawLightBlackAlpha)
    }

    @Test func textItemSupportsSelectionAccessibilityAndTruncation() throws {
        let ctx = DisplayContext(appearance: .testAppearance)
        let truncatedItem = TextItem(
            id: "card-1",
            text: String(repeating: "Waterfall card caption with truncation ", count: 6),
            alignment: .center,
            options: TextLayoutOptions(lineSpacing: 2, maximumNumberOfLines: 2),
            insets: DisplayEdgeInsets(all: 10),
            backgroundColor: .tertiary,
            cornerRadius: 8,
            accessibilityLabel: "Custom card label")

        #expect(truncatedItem.selectableUTF16Length(context: ctx) == truncatedItem.content.length)
        #expect(truncatedItem.selectableText(context: ctx) == truncatedItem.content.text)
        #expect(
            truncatedItem.accessibilityDescriptor(context: ctx)
                == DisplayAccessibilityDescriptor(label: "Custom card label"))

        let nonSelectable = TextItem(
            id: "plain", text: "Unselectable", isSelectable: false)
        #expect(nonSelectable.selectableUTF16Length(context: ctx) == nil)
        #expect(nonSelectable.selectableText(context: ctx) == nil)

        let empty = TextItem(id: "empty", text: "")
        #expect(empty.accessibilityDescriptor(context: ctx) == nil)
        let emptyPrepared = try #require(
            empty.prepare(for: DisplaySizeConstraint(width: 200), context: ctx, previous: nil)
                as? TextItem.Prepared)
        #expect(emptyPrepared.textSegments.isEmpty)
        #expect(emptyPrepared.paintedBounds(in: emptyPrepared.size) == .zero)

        let cardPrepared = try #require(
            truncatedItem.prepare(
                for: DisplaySizeConstraint(width: 180, maxHeight: 40), context: ctx, previous: nil)
                as? TextItem.Prepared)
        #expect(cardPrepared.layout.isTruncated)
        #expect(cardPrepared.layout.lines.count == 2)
        #expect(cardPrepared.size.height <= 40)
        // Review regression (Finding 4): selection rects never bleed below maxHeight.
        let clippedRects = cardPrepared.selectionRects(for: 0..<cardPrepared.selectableLength)
        #expect(!clippedRects.isEmpty)
        for rect in clippedRects {
            #expect(rect.maxY <= cardPrepared.size.height + 0.01)
        }

    }

    /// Accents above the first line and marks below the last fit in what the item says it paints.
    @Test(arguments: [15.0, 34, 60])
    func paintedBoundsHoldAllTheInk(size: Double) throws {
        let font = TextFont(font: CTFontCreateWithName("Helvetica" as CFString, size, nil))
        let item = TextItem(id: "a", text: "Åse Ấy ậ gjp مرحبا إلى กู้", font: font, insets: DisplayEdgeInsets(all: 40))
        let prepared = item.prepare(for: DisplaySizeConstraint(width: 400), context: DisplayContext(), previous: nil)
        let bounds = prepared.paintedBounds(in: prepared.size)
        let pixels = try Self.renderPixels(prepared, appearance: .testAppearance)
        let rows = Int(ceil(prepared.size.height))
        let perRow = pixels.count / rows
        let inked = (0..<rows).filter { y in pixels[(y * perRow)..<((y + 1) * perRow)].contains { $0 != 0 } }
        #expect(CGFloat(try #require(inked.first)) >= bounds.minY)
        #expect(CGFloat(try #require(inked.last)) < bounds.maxY)
        // Short text at the far side paints only there.
        var trailing = StyledText("abc", font: font)
        trailing.paragraphs = [StyledParagraph(start: 0, alignment: .trailing)]
        let short = TextLayoutEngine.layout(trailing, width: 400)
        let line = short.lines[0]
        let tight = TextItem.Prepared.tightTextBounds(short, at: .zero, in: CGSize(width: 600, height: 200))
        #expect((line.x - 5..<line.x).contains(tight.minX))
        #expect((400...405).contains(tight.maxX))
        // With room for a rule or a bar beside the text.
        let wide = TextItem.Prepared.tightTextBounds(
            TextLayoutEngine.layout(StyledText("abc", font: .system()), width: 400), at: CGPoint(x: 0, y: 50),
            in: CGSize(width: 600, height: 200), expandsToFullWidth: true)
        #expect(wide.minX == 0 && wide.width == 600)
        #expect(wide.minY <= 46 && wide.maxY >= 70)
    }
}
