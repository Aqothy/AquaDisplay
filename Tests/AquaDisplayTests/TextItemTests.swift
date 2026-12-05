import AquaText
import CoreGraphics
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
            item.prepare(for: DisplaySizeConstraint(width: 240), context: ctx, previous: wide)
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
            grownItem.prepare(for: DisplaySizeConstraint(width: 480), context: ctx, previous: wide)
                as? TextItem.Prepared)
        #expect(grown.unchangedHeight(from: wide) > wide.size.height - 60)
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

    @Test func textItemSupportsSelectionAccessibilityTruncationAndControllerLayouts() async throws {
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

        // Mount TextItems through DisplayController in WaterfallLayout and select across them.
        let waterfall = WaterfallLayout(
            columns: .fixed(2), columnSpacing: 12, rowSpacing: 12,
            insets: DisplayEdgeInsets(all: 12))
        let controller = DisplayController(
            configuration: DisplayConfiguration(layout: waterfall, laysOutItems: true))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        controller.setItems([
            TextItem(id: "a", text: "First card", insets: DisplayEdgeInsets(all: 8)),
            TextItem(id: "b", text: "Second card", insets: DisplayEdgeInsets(all: 8)),
        ])
        controller.attach(host)
        for _ in 0..<80 where controller.isAwaitingInitialAlignment {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.isAwaitingInitialAlignment)
        #expect(controller.itemFrame(forItemAt: 0).minX < controller.itemFrame(forItemAt: 1).minX)
        controller.selectAll()
        #expect(controller.selectedText() == "First card\nSecond card")
    }
}
