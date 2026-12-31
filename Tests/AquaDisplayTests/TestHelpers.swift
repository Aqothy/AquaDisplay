import CoreGraphics
import CoreText
import Foundation
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

extension DisplayItemMounter {
    convenience init(container: CALayer, overlays: DisplayPlatformView = DisplayPlatformView(frame: .zero)) {
        self.init(
            container: container, overlayHost: DisplayOverlayHost(container: overlays),
            regionHost: ScrollableRegionHost(container: DisplayPlatformView(frame: .zero)))
    }
}

struct TestRNG: RandomNumberGenerator {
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

enum TestFonts {
    static let body: TextFont = {
        let font =
            CTFontCreateUIFontForLanguage(.system, 15, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        return TextFont(font: font)
    }()

    static let code: TextFont = {
        let font =
            CTFontCreateUIFontForLanguage(.userFixedPitch, 13, nil)
            ?? CTFontCreateWithName("Menlo-Regular" as CFString, 13, nil)
        return TextFont(font: font)
    }()

    static var codeTabInterval: CGFloat {
        var zero: UniChar = 0x30
        var glyph: CGGlyph = 0
        CTFontGetGlyphsForCharacters(code.font, &zero, &glyph, 1)
        return 4 * CGFloat(CTFontGetAdvancesForGlyphs(code.font, .horizontal, &glyph, nil, 1))
    }
}

extension DisplayAppearance {
    static var testAppearance: DisplayAppearance {
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        return DisplayAppearance(
            isDark: false,
            selectionColor: black,
            inactiveSelectionColor: black,
            colors: TextColorMap(primary: black, secondary: black, tertiary: black))
    }
}

extension DisplayController {
    /// Whether all there is to lay out near the view is.
    var isIdle: Bool { layoutAhead == nil && rest == nil && lateLayouts.isEmpty && !isAwaitingInitialAlignment }

    /// Makes each frame wait for all that is in view, so that a test sees the same on a busy Mac.
    func waitsForLayouts() { longestWait = 600 }

    func attach(_ host: FakeDisplayHost) {
        if longestWait > 0 { waitsForLayouts() }
        attach(host as any DisplayViewportHost)
    }
}

@MainActor
final class FakeDisplayHost: DisplayViewportHost {
    var viewport: DisplayViewport?
    var isLiveScrolling = false
    var viewportTop: CGFloat = 0
    var scale: CGFloat = 2
    var documentHeight: CGFloat = 0
    var isContentVisible = false
    var placementRequests = 0
    var selectionDisplayRequests = 0
    var selectedTextWillChangeCount = 0
    var selectedTextDidChangeCount = 0
    var needsFrameUpdates = false
    var stopDecelerationCount = 0
    var onDocumentHeightChange: ((CGFloat) -> Void)?

    init(viewport: DisplayViewport? = DisplayViewport(size: CGSize(width: 640, height: 480))) {
        self.viewport = viewport
    }

    func setDocumentHeight(_ height: CGFloat) {
        documentHeight = height
        onDocumentHeightChange?(height)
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

    func selectedTextWillChange() {
        // A will without its did means the controller interleaved two edits.
        #expect(selectedTextWillChangeCount == selectedTextDidChangeCount)
        selectedTextWillChangeCount += 1
    }

    func selectedTextDidChange() {
        selectedTextDidChangeCount += 1
        #expect(selectedTextWillChangeCount == selectedTextDidChangeCount)
    }

    func stopDeceleration() {
        stopDecelerationCount += 1
    }

    func simulateReaderScroll(to top: CGFloat, controller: DisplayController) {
        viewportTop = top
        controller.viewportDidChange()
    }
}

struct TestTextItem: SelectableDisplayItem, AccessibleDisplayItem, Equatable {
    let id: String
    let groupID: String
    let selectionGroupID: String?
    let text: String
    let isSelectable: Bool
    let copyBreak: CopyBreak

    init(
        id: String,
        text: String,
        groupID: String? = nil,
        selectionGroupID: String? = nil,
        isSelectable: Bool = true,
        copyBreak: CopyBreak = .line
    ) {
        self.id = id
        self.groupID = groupID ?? id
        self.selectionGroupID = selectionGroupID
        self.text = text
        self.isSelectable = isSelectable
        self.copyBreak = copyBreak
    }

    func selectableUTF16Length(context: DisplayContext) -> Int? {
        isSelectable ? text.utf16.count : nil
    }
    func selectableText(context: DisplayContext) -> String? { isSelectable ? text : nil }
    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        text.isEmpty ? nil : DisplayAccessibilityDescriptor(label: text)
    }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        let font = TestFonts.body
        let lineHeight = font.lineHeight + 2
        let charsPerLine = max(
            1, Int((max(1, constraint.width) / max(6, font.pointSize * 0.52)).rounded(.down)))
        let lines = max(1, (text.count + charsPerLine - 1) / charsPerLine)
        return CGSize(width: constraint.width, height: max(1, ceil(CGFloat(lines) * lineHeight + 12)))
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        let available = max(1, constraint.width)
        let styled = StyledText(text, font: TestFonts.body)
        let options = TextLayoutOptions(lineSpacing: 2)
        let layout = TextLayoutEngine.layout(
            styled, width: available, options: options,
            previous: (previous?.item as? Prepared)?.layout.prepared)
        let origin = CGPoint(x: 0, y: 6)
        return Prepared(
            layout: layout, origin: origin,
            size: CGSize(width: available, height: max(1, ceil(12 + layout.size.height))),
            isSelectable: isSelectable)
    }

    struct Prepared: SelectablePreparedItem {
        let layout: TextLayout
        let origin: CGPoint
        let size: CGSize
        let isSelectable: Bool

        var textSegments: [TextSegment] {
            isSelectable ? [TextSegment(layout: layout, origin: origin, start: 0)] : []
        }

        func paintedBounds(in itemSize: CGSize) -> CGRect {
            Self.tightTextBounds(layout, at: origin, in: itemSize)
        }

        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            TextRenderer.draw(
                layout, at: origin, clip: clip, colors: displayContext.colors, in: context)
        }

        func unchangedHeight(from previous: any DisplayPreparedItem) -> CGFloat {
            guard let old = previous as? Prepared, old.origin == origin else { return 0 }
            return origin.y + TextDiff.unchangedHeight(old.layout, layout)
        }
    }
}

/// Holds ``GatedItem`` preparation until the test opens it, counting the runs.
final class Gate: Sendable {
    private let state: Mutex<(isOpen: Bool, runs: Int)>

    init(isOpen: Bool = false) {
        state = Mutex((isOpen, 0))
    }

    var runs: Int { state.withLock { $0.runs } }
    func open() { state.withLock { $0.isOpen = true } }
    func close() { state.withLock { $0.isOpen = false } }

    func pass() {
        state.withLock { $0.runs += 1 }
        while !state.withLock({ $0.isOpen }) { Thread.sleep(forTimeInterval: 0.001) }
    }
}

/// A fixed-height item whose preparation waits at its gate, so a test can act while it runs.
struct GatedItem: DisplayItem {
    let id: String
    var height: CGFloat = 40
    var gate = Gate(isOpen: true)

    func isContentEqual(to other: any DisplayItem) -> Bool {
        guard let other = other as? GatedItem else { return false }
        return other.id == id && other.height == height && other.gate === gate
    }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: height)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        gate.pass()
        return EmptyPreparedItem(width: constraint.width, height: height)
    }
}

struct LazyPlaceholderItem: ExpandableDisplayItem, SelectableDisplayItem, Equatable {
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

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: estimated)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(width: constraint.width, height: estimated)
    }

    func expand(context: DisplayContext) -> [any DisplayItem] {
        expandedParts.enumerated().map { idx, part in
            TestTextItem(
                id: "\(groupID)#\(idx)", text: part, groupID: groupID,
                selectionGroupID: selectionGroupID)
        }
    }

    func selectableUTF16Length(context: DisplayContext) -> Int? { sourceText.utf16.count }
    func selectableText(context: DisplayContext) -> String? { sourceText }
    func renderedSelectableText(context: DisplayContext) -> String? {
        expandedParts.joined(separator: "\n")
    }
}

struct WideCodeTestItem: SelectableDisplayItem, Equatable {
    let id: String
    let code: String

    func selectableUTF16Length(context: DisplayContext) -> Int? { code.utf16.count }
    func selectableText(context: DisplayContext) -> String? { code }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 60)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        let prepared = PreparedText(
            code: code, font: TestFonts.code, lineHeight: TestFonts.code.lineHeight + 4,
            tabInterval: TestFonts.codeTabInterval)
        let layout = prepared.fit(width: constraint.width)
        return Prepared(layout: layout, width: constraint.width)
    }

    nonisolated struct Prepared: SelectablePreparedItem, ScrollableRegionPreparedItem {
        let layout: TextLayout
        let width: CGFloat

        var size: CGSize { CGSize(width: width, height: max(1, ceil(layout.size.height + 16))) }
        var textSegments: [TextSegment] {
            [TextSegment(layout: layout, origin: CGPoint(x: 8, y: 8), start: 0)]
        }
        var selectableString: String { layout.string }
        var selectableLength: Int { layout.length }

        var scrollableRegion: DisplayScrollableRegion? {
            guard layout.size.width + 16 > width else { return nil }
            return DisplayScrollableRegion(
                content: Body(layout: layout, width: layout.size.width + 16),
                frame: CGRect(x: 0, y: 0, width: width, height: size.height),
                contentWidth: layout.size.width + 16)
        }

        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            guard scrollableRegion == nil else { return }
            TextRenderer.draw(
                layout, at: CGPoint(x: 8, y: 8), clip: clip, colors: displayContext.colors,
                in: context)
        }

        nonisolated struct Body: SelectablePreparedItem {
            let layout: TextLayout
            let width: CGFloat
            var size: CGSize { CGSize(width: width, height: max(1, ceil(layout.size.height + 16))) }
            var textSegments: [TextSegment] {
                [TextSegment(layout: layout, origin: CGPoint(x: 8, y: 8), start: 0)]
            }
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
                TextRenderer.draw(
                    layout, at: CGPoint(x: 8, y: 8), clip: clip, colors: displayContext.colors,
                    in: context)
            }
        }
    }
}

/// A card with a title and a button, around a grid of cells that scrolls sideways when it is too wide.
struct GridTestItem: SelectableDisplayItem, Equatable {
    let id: String
    let title: String
    let rows: [[String]]

    private var text: String { rows.map { $0.joined() }.joined() }
    func selectableUTF16Length(context: DisplayContext) -> Int? { text.utf16.count }
    func selectableText(context: DisplayContext) -> String? { text }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: CGFloat(30 + rows.count * 24))
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        func layout(_ text: String) -> TextLayout {
            TextLayoutEngine.layout(StyledText(text, font: TestFonts.body), width: 130)
        }
        var (segments, top, start) = ([TextSegment](), CGFloat(0), 0)
        for row in rows {
            let cells = row.map(layout)
            for (column, cell) in cells.enumerated() {
                segments.append(TextSegment(layout: cell, origin: CGPoint(x: 10 + CGFloat(column) * 150, y: top + 4), start: start))
                start += cell.length
            }
            top += (cells.map(\.size.height).max() ?? 0) + 8
        }
        let grid = Grid(textSegments: segments, size: CGSize(width: CGFloat(rows[0].count) * 150, height: ceil(top)))
        return Prepared(title: layout(title), grid: grid, size: CGSize(width: constraint.width, height: 30 + grid.size.height))
    }

    nonisolated struct Prepared: SelectablePreparedItem, ScrollableRegionPreparedItem, OverlayPreparedItem {
        let title: TextLayout
        let grid: Grid
        let size: CGSize

        private var gridFrame: CGRect { CGRect(x: 0, y: 30, width: size.width, height: grid.size.height) }
        var textSegments: [TextSegment] {
            grid.textSegments.map {
                TextSegment(layout: $0.layout, origin: CGPoint(x: $0.origin.x, y: $0.origin.y + 30), start: $0.start)
            }
        }
        var backgroundShape: DisplayBackgroundShape? {
            DisplayBackgroundShape(frame: CGRect(origin: .zero, size: size), fill: .secondary, cornerRadius: 4)
        }
        var scrollableRegion: DisplayScrollableRegion? {
            grid.size.width > size.width
                ? DisplayScrollableRegion(content: grid, frame: gridFrame, contentWidth: grid.size.width) : nil
        }
        func overlaySlots() -> [DisplayOverlaySlot] {
            let frame = CGRect(x: size.width - 60, y: 4, width: 52, height: 22)
            return [DisplayOverlaySlot(id: "copy", reuseIdentifier: "button", frame: frame, payload: title.string)]
        }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            TextRenderer.draw(title, at: CGPoint(x: 10, y: 4), clip: clip, colors: displayContext.colors, in: context)
            guard scrollableRegion == nil else { return }
            context.saveGState()
            context.translateBy(x: 0, y: 30)
            grid.draw(in: context, clip: clip.offsetBy(dx: 0, dy: -30), displayContext: displayContext)
            context.restoreGState()
        }
    }

    nonisolated struct Grid: SelectablePreparedItem {
        let textSegments: [TextSegment]
        let size: CGSize

        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            for cell in textSegments {
                TextRenderer.draw(cell.layout, at: cell.origin, clip: clip, colors: displayContext.colors, in: context)
            }
        }
    }
}

struct OverlayTestItem: DisplayItem, Equatable {
    let id: String
    let label: String
    let height: CGFloat

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: height)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        Prepared(
            size: CGSize(width: constraint.width, height: height),
            slots: [
                DisplayOverlaySlot(
                    id: id,
                    reuseIdentifier: "badge",
                    frame: CGRect(x: 8, y: 6, width: 48, height: 24),
                    payload: label)
            ])
    }

    struct Prepared: OverlayPreparedItem {
        let size: CGSize
        let slots: [DisplayOverlaySlot]

        func overlaySlots() -> [DisplayOverlaySlot] { slots }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
    }
}

enum TestImageHelpers {
    static func makeSolidImage(
        width: Int = 80, height: Int = 60, r: CGFloat = 1, g: CGFloat = 0, b: CGFloat = 0,
        a: CGFloat = 1
    ) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let alpha: CGImageAlphaInfo = a < 1 ? .premultipliedFirst : .noneSkipFirst
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: cs, bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        ctx.setFillColor(red: r, green: g, blue: b, alpha: a)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    /// An image of the size the decoder gives a source of `size` for `request`.
    static func decoded(from size: CGSize, for request: DisplayImageRequest) throws -> CGImage {
        let long = DisplayImageDecoder.longSide(of: size, for: request)
        let scale = CGFloat(long) / max(size.width, size.height)
        return try makeSolidImage(
            width: max(1, Int((size.width * scale).rounded())), height: max(1, Int((size.height * scale).rounded())))
    }

    static func makeQuadrantImage(width: Int, height: Int, hasAlpha: Bool = false) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let alpha: CGImageAlphaInfo = hasAlpha ? .premultipliedFirst : .noneSkipFirst
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: cs, bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        // CGContext is bottom-up: top half is y = height/2 ..< height.
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)  // Top-Left: Red
        ctx.fill(CGRect(x: 0, y: height / 2, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)  // Top-Right: Green
        ctx.fill(CGRect(x: width / 2, y: height / 2, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)  // Bottom-Left: Blue
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 1, green: 1, blue: 0, alpha: hasAlpha ? 0.5 : 1)  // Bottom-Right: Yellow
        ctx.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height / 2))
        return try #require(ctx.makeImage())
    }

    @MainActor
    static func waitUntil(
        timeout: Duration = .seconds(60), _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }
}

/// Two columns of text separated by a tab, as a table row sets its cells.
struct ColumnsTestItem: SelectableDisplayItem, Equatable {
    let id: String
    let columns: [String]
    let hasHitRects: Bool
    var text: String { columns.joined(separator: "\t") }

    func selectableUTF16Length(context: DisplayContext) -> Int? { text.utf16.count }
    func selectableText(context: DisplayContext) -> String? { text }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 20)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        let width = constraint.width / CGFloat(columns.count)
        var segments: [TextSegment] = []
        let layouts = columns.map { TextLayoutEngine.layout(StyledText($0, font: .system()), width: width - 12) }
        let height = layouts.map(\.size.height).max() ?? 1
        for (index, layout) in layouts.enumerated() {
            let x = CGFloat(index) * width
            segments.append(
                TextSegment(
                    layout: layout, origin: CGPoint(x: x, y: 0), start: segments.last.map { $0.end + 1 } ?? 0,
                    hitRect: hasHitRects ? CGRect(x: x, y: 0, width: width, height: height) : nil))
        }
        return Prepared(
            textSegments: segments, selectableString: text, size: CGSize(width: constraint.width, height: height))
    }

    nonisolated struct Prepared: SelectablePreparedItem {
        let textSegments: [TextSegment]
        let selectableString: String
        let size: CGSize
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
    }
}
