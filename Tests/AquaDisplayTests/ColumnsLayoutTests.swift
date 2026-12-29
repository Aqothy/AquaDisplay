import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay

/// Columns of cards, each in the column that is shortest so far. A list can have any layout, and this one puts items
/// beside each other.
struct ColumnsLayout: DisplayLayout {
    /// As many as fit if there is no fixed number.
    var columns: Int?
    var minimumWidth: CGFloat = 180
    var columnSpacing: CGFloat = 12
    var rowSpacing: CGFloat = 12
    var inset: CGFloat = 12
    private var width: CGFloat = 0
    private var sizes: [CGSize] = []
    private var frames: [CGRect] = []

    init(columns: Int? = nil, minimumWidth: CGFloat = 180, rowSpacing: CGFloat = 12, inset: CGFloat = 12) {
        (self.columns, self.minimumWidth, self.rowSpacing, self.inset) = (columns, minimumWidth, rowSpacing, inset)
    }

    var count: Int { sizes.count }
    private(set) var contentSize = CGSize.zero

    private func columnCount(for width: CGFloat) -> Int {
        columns ?? max(1, Int((width - 2 * inset + columnSpacing) / (minimumWidth + columnSpacing)))
    }

    func constraint(forViewportWidth width: CGFloat) -> DisplaySizeConstraint {
        let count = CGFloat(columnCount(for: width))
        return DisplaySizeConstraint(width: ((width - 2 * inset - (count - 1) * columnSpacing) / count).rounded(.down))
    }

    mutating func setViewportWidth(_ width: CGFloat) {
        self.width = width
        place()
    }

    mutating func replaceSizes(in range: Range<Int>, with sizes: [CGSize]) {
        self.sizes.replaceSubrange(range, with: sizes)
        place()
    }

    private mutating func place() {
        let columnWidth = constraint(forViewportWidth: width).width
        var ends = [CGFloat](repeating: inset, count: columnCount(for: width))
        frames = sizes.map { size in
            let column = ends.indices.min { ends[$0] < ends[$1] } ?? 0
            let frame = CGRect(
                x: inset + CGFloat(column) * (columnWidth + columnSpacing), y: ends[column], width: columnWidth, height: max(1, size.height))
            ends[column] = frame.maxY + rowSpacing
            return frame
        }
        contentSize = CGSize(width: width, height: (frames.map(\.maxY).max() ?? inset) + inset)
    }

    func size(at index: Int) -> CGSize { sizes[index] }
    func frame(forItemAt index: Int) -> CGRect { frames[index] }
    func indices(overlapping rect: CGRect) -> [Int] { frames.indices.filter { frames[$0].intersects(rect) } }

    func indexClosest(to point: CGPoint) -> Int? {
        func distance(_ frame: CGRect) -> CGFloat {
            hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
        }
        return frames.indices.min { distance(frames[$0]) < distance(frames[$1]) }
    }
}

struct ColumnsLayoutTests {
    @MainActor
    @Test func controllerAndLayoutSwitchingWorkBetweenListAndColumns() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(layout: ColumnsLayout(columns: 2), laysOutItems: true))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 436, height: 400)))
        let items: [any DisplayItem] = (0..<8).map {
            TestTextItem(id: "card-\($0)", text: "Card \($0) content text")
        }
        controller.setItems(items)
        controller.attach(host)
        for _ in 0..<80 where controller.isAwaitingInitialAlignment {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.isAwaitingInitialAlignment)

        // Two columns at width 436: (436 - 24 - 12) / 2 = 200 each.
        let f0 = controller.layout.frame(forItemAt: 0)
        let f1 = controller.layout.frame(forItemAt: 1)
        #expect(f0.width == 200)
        #expect(f1.width == 200)
        #expect(f0.minX == 12)
        #expect(f1.minX == 224)
        #expect(f0.minY == f1.minY)

        // Tap hit-testing resolves both columns accurately.
        let hit1 = controller.itemID(atDocumentPoint: CGPoint(x: f1.midX, y: f1.midY))
        #expect(hit1?.id == "card-1")

        // Dynamic switch to 1D ListLayout reflows into single centered column.
        controller.setLayout(ListLayout(maxWidth: 360, horizontalPadding: 16))
        let listF0 = controller.layout.frame(forItemAt: 0)
        let listF1 = controller.layout.frame(forItemAt: 1)
        #expect(listF0.width == 360)
        #expect(listF0.minX == listF1.minX)
        #expect(listF1.minY > listF0.minY)
    }

    /// Bottom-pinned columns of 24 cards, 420 pt wide (two columns), after its first
    /// reveal.
    @MainActor
    private func settledBottomPinnedColumns() async throws -> (DisplayController, FakeDisplayHost, ColumnsLayout) {
        let adaptive = ColumnsLayout()
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: adaptive, laysOutItems: true, scrollBehavior: .bottomPinned))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 420, height: 300)))
        host.onDocumentHeightChange = { [weak host, weak controller] height in
            guard let host, let viewport = host.viewport else { return }
            let maxTop = max(0, height - viewport.visibleHeight)
            if host.viewportTop > maxTop {
                host.viewportTop = maxTop
                controller?.viewportDidChange()
            }
        }
        let items: [any DisplayItem] = (0..<24).map {
            TestTextItem(id: "c\($0)", text: "Card \($0) with enough text to wrap cleanly.")
        }
        controller.setItems(items)
        controller.attach(host)
        for _ in 0..<80 where controller.isAwaitingInitialAlignment {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.isFollowing)
        #expect(controller.hasMeasuredSizes)
        return (controller, host, adaptive)
    }

    /// 420 pt holds two columns of 192 pt and 624 pt three: the item width stays, the document
    /// gets shorter.
    @MainActor
    private func widenToThreeColumns(_ controller: DisplayController, _ host: FakeDisplayHost) {
        host.viewport = DisplayViewport(size: CGSize(width: 624, height: 300))
        controller.viewportDidChange()
    }

    @MainActor
    @Test func wideningToMoreColumnsOfTheSameWidthKeepsFollowingAndSizes() async throws {
        let (controller, host, _) = try await settledBottomPinnedColumns()
        var readerScrollCount = 0
        controller.onReaderScroll = { (_: ScrollFollowPolicy.ReaderScroll) in readerScrollCount += 1 }
        let previousHeight = host.documentHeight
        widenToThreeColumns(controller, host)
        #expect(controller.isFollowing)
        #expect(readerScrollCount == 0)
        #expect(host.documentHeight < previousHeight)
        #expect(controller.hasMeasuredSizes)
    }

    @MainActor
    @Test func setLayoutWithTheSameItemConstraintKeepsPreparedSizes() async throws {
        let (controller, _, adaptive) = try await settledBottomPinnedColumns()
        let preparedHeight = controller.layout.frame(forItemAt: 23).height
        #expect(controller.preparedEntry(forItemAt: 23)?.height == preparedHeight)
        var spaced = adaptive
        spaced.rowSpacing = 24
        controller.setLayout(spaced)
        #expect(controller.layout.frame(forItemAt: 23).height == preparedHeight)
        #expect(controller.hasMeasuredSizes)
    }

    @MainActor
    @Test func columnSelectionRectsCoverTheColumnsBetweenEndsInOneColumn() async throws {
        let (controller, host, _) = try await settledBottomPinnedColumns()
        widenToThreeColumns(controller, host)
        let rects = controller.columnSelectionRects(
            from: TextPosition(itemID: "c20", offset: 0),
            to: TextPosition(itemID: "c23", offset: 4))
        #expect(Set(rects.map { Int($0.rect.minX.rounded()) }).count == 3)
    }

    @MainActor
    @Test func unpreparedSelectionEndsAreNotHandles() {
        let partial = DisplayController(
            configuration: DisplayConfiguration(
                layout: ColumnsLayout(columns: 2), laysOutItems: false))
        partial.setViewportWidth(436)
        let partialItems = (0..<4).map { TestTextItem(id: "p\($0)", text: "Card \($0)") }
        partial.setItems(partialItems)
        let partialConstraint = partial.layout.constraint(forViewportWidth: 436)
        for i in 1...2 {
            let prepared = partialItems[i].prepare(
                for: partialConstraint, context: partial.context, previous: nil)
            partial.storePreparedItem(
                PreparedEntry(
                    itemID: partialItems[i].id, key: partial.currentKey(forItemAt: i),
                    content: prepared))
        }
        let partialRects = partial.columnSelectionRects(
            from: TextPosition(itemID: "p0", offset: 0),
            to: TextPosition(itemID: "p3", offset: 4))
        #expect(!partialRects.isEmpty)
        #expect(partialRects.allSatisfy { !$0.isStart && !$0.isEnd })
    }
}
