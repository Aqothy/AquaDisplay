import CoreGraphics
import Foundation

@testable import AquaCanvas

struct TestRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: Range<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound)
        return range.lowerBound + Int(next() % span)
    }

    mutating func chance(_ percent: Int) -> Bool {
        int(in: 0..<100) < percent
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[int(in: 0..<items.count)]
    }
}

extension TextPalette {
    static var testPalette: TextPalette {
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        return TextPalette(
            primary: black, secondary: black, tertiary: black, separator: black,
            inlineCodeBackground: black, surfaceBackground: black, surfaceBorder: black,
            accentSurface: black, warning: black, error: black, selection: black,
            inactiveSelection: black, isDark: false)
    }
}

@MainActor
final class FakeCanvasHost: CanvasViewportHost {
    var viewport: CanvasViewport?
    var viewportTop: CGFloat = 0
    var scale: CGFloat = 2
    var documentHeight: CGFloat = 0
    var isContentVisible = false
    var placementRequests = 0
    var selectionDisplayRequests = 0
    var needsFrameUpdates = false
    var animatesJumps = false
    var stopDecelerationCount = 0

    init(viewport: CanvasViewport? = CanvasViewport(size: CGSize(width: 640, height: 480))) {
        self.viewport = viewport
    }

    func setDocumentHeight(_ height: CGFloat) {
        documentHeight = height
    }

    func setViewportTop(_ top: CGFloat) {
        let maxTop =
            viewport.map { max(0, documentHeight - $0.visibleHeight) } ?? max(0, documentHeight)
        viewportTop = min(max(0, top), maxTop)
    }

    func setContentVisible(_ visible: Bool) {
        isContentVisible = visible
    }

    func setNeedsItemPlacement() {
        placementRequests += 1
    }

    func setNeedsFrameUpdates(_ needed: Bool) {
        needsFrameUpdates = needed
    }

    func setNeedsSelectionDisplay() {
        selectionDisplayRequests += 1
    }

    func stopDeceleration() {
        stopDecelerationCount += 1
    }

    func simulateReaderScroll(to top: CGFloat, controller: CanvasController) {
        viewportTop = top
        controller.viewportDidChange()
    }
}

struct TestTextItem: SelectableCanvasItem, AccessibleCanvasItem, Equatable {
    let id: String
    let groupID: String
    let selectionGroupID: String?
    let text: String
    let isSelectable: Bool

    init(
        id: String,
        text: String,
        groupID: String? = nil,
        selectionGroupID: String? = nil,
        isSelectable: Bool = true
    ) {
        self.id = id
        self.groupID = groupID ?? id
        self.selectionGroupID = selectionGroupID
        self.text = text
        self.isSelectable = isSelectable
    }

    func selectableUTF16Length(style: TextStyle) -> Int? { isSelectable ? text.utf16.count : nil }
    func selectableText(style: TextStyle) -> String? { isSelectable ? text : nil }
    func accessibilityDescriptor(style: TextStyle) -> CanvasAccessibilityDescriptor? {
        text.isEmpty ? nil : CanvasAccessibilityDescriptor(label: text)
    }

    func estimatedHeight(width: CGFloat, style: TextStyle) -> CGFloat {
        let font = style.font(.body)
        let lineHeight = font.lineHeight + style.lineSpacing
        let charsPerLine = max(
            1, Int((max(1, width) / max(6, font.pointSize * 0.52)).rounded(.down)))
        let lines = max(1, (text.count + charsPerLine - 1) / charsPerLine)
        return max(1, ceil(CGFloat(lines) * lineHeight + 12))
    }

    func prepare(width: CGFloat, style: TextStyle, previous: (any CanvasPreparedItem)?)
        -> any CanvasPreparedItem
    {
        let available = max(1, width)
        var styled = StyledText()
        styled.append(text, font: style.font(.body), style: TextRunStyle())
        let options = TextLayoutEngine.Options(lineSpacing: style.lineSpacing)
        let layout = TextLayoutEngine.layout(
            styled, width: available, options: options,
            previous: (previous as? Prepared)?.layout.prepared)
        let origin = CGPoint(x: 0, y: 6)
        return Prepared(
            layout: layout, origin: origin, height: max(1, ceil(12 + layout.size.height)),
            isSelectable: isSelectable)
    }

    struct Prepared: SelectablePreparedItem {
        let layout: TextLayout
        let origin: CGPoint
        let height: CGFloat
        let isSelectable: Bool

        var textSegments: [TextSegment] {
            isSelectable ? [TextSegment(layout: layout, origin: origin, start: 0)] : []
        }

        func paintedBounds(drawsScrollableRegion: Bool, itemWidth: CGFloat, itemHeight: CGFloat)
            -> CGRect
        {
            Self.tightTextBounds(layout, at: origin, itemWidth: itemWidth, itemHeight: itemHeight)
        }

        func draw(
            in context: CGContext, clip: CGRect, palette: TextPalette, drawsScrollableRegion: Bool
        ) {
            TextRenderer.draw(layout, at: origin, clip: clip, palette: palette, in: context)
        }

        func unchangedHeight(from previous: any CanvasPreparedItem) -> CGFloat {
            guard let old = previous as? Prepared, old.origin == origin else { return 0 }
            return origin.y + TextDiff.unchangedHeight(old.layout, layout)
        }
    }
}

struct LazyPlaceholderItem: ExpandableCanvasItem, SelectableCanvasItem, Equatable {
    let id: String
    let groupID: String
    let selectionGroupID: String?
    let sourceText: String
    let expandedParts: [String]
    let estimated: CGFloat

    init(
        id: String,
        groupID: String,
        selectionGroupID: String? = nil,
        sourceText: String,
        expandedParts: [String],
        estimated: CGFloat = 80
    ) {
        self.id = id
        self.groupID = groupID
        self.selectionGroupID = selectionGroupID
        self.sourceText = sourceText
        self.expandedParts = expandedParts
        self.estimated = estimated
    }

    func estimatedHeight(width: CGFloat, style: TextStyle) -> CGFloat { estimated }

    func prepare(width: CGFloat, style: TextStyle, previous: (any CanvasPreparedItem)?)
        -> any CanvasPreparedItem
    {
        EmptyPreparedItem(height: estimated)
    }

    func expand(style: TextStyle) -> [any CanvasItem] {
        expandedParts.enumerated().map { idx, part in
            TestTextItem(
                id: "\(groupID)#\(idx)", text: part, groupID: groupID,
                selectionGroupID: selectionGroupID)
        }
    }

    func selectableUTF16Length(style: TextStyle) -> Int? { sourceText.utf16.count }
    func selectableText(style: TextStyle) -> String? { sourceText }
    func renderedSelectableText(style: TextStyle) -> String? {
        expandedParts.joined(separator: "\n")
    }
}

struct WideCodeTestItem: SelectableCanvasItem, Equatable {
    let id: String
    let code: String

    func selectableUTF16Length(style: TextStyle) -> Int? { code.utf16.count }
    func selectableText(style: TextStyle) -> String? { code }
    func estimatedHeight(width: CGFloat, style: TextStyle) -> CGFloat { 60 }

    func prepare(width: CGFloat, style: TextStyle, previous: (any CanvasPreparedItem)?)
        -> any CanvasPreparedItem
    {
        let prepared = PreparedText(code: code, style: style)
        let layout = prepared.fit(width: width)
        return Prepared(layout: layout, width: width)
    }

    nonisolated struct Prepared: SelectablePreparedItem, ScrollableRegionPreparedItem {
        let layout: TextLayout
        let width: CGFloat

        var height: CGFloat { max(1, ceil(layout.size.height + 16)) }
        var textSegments: [TextSegment] {
            [TextSegment(layout: layout, origin: CGPoint(x: 8, y: 8), start: 0)]
        }
        var selectableString: String { layout.string }
        var selectableLength: Int { layout.length }

        var scrollableRegion: CanvasScrollableRegion? {
            guard layout.size.width + 16 > width else { return nil }
            return CanvasScrollableRegion(
                content: Body(layout: layout),
                frame: CGRect(x: 0, y: 0, width: width, height: height),
                contentWidth: layout.size.width + 16)
        }

        func draw(
            in context: CGContext, clip: CGRect, palette: TextPalette, drawsScrollableRegion: Bool
        ) {
            guard drawsScrollableRegion else { return }
            TextRenderer.draw(
                layout, at: CGPoint(x: 8, y: 8), clip: clip, palette: palette, in: context)
        }

        nonisolated struct Body: SelectablePreparedItem {
            let layout: TextLayout
            var height: CGFloat { max(1, ceil(layout.size.height + 16)) }
            var textSegments: [TextSegment] {
                [TextSegment(layout: layout, origin: CGPoint(x: 8, y: 8), start: 0)]
            }
            func draw(
                in context: CGContext, clip: CGRect, palette: TextPalette,
                drawsScrollableRegion: Bool
            ) {
                TextRenderer.draw(
                    layout, at: CGPoint(x: 8, y: 8), clip: clip, palette: palette, in: context)
            }
        }
    }
}
