import CoreGraphics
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

/// What stays where it is in the view while the items, their sizes, or the view change.
extension ReaderInputTests {
    /// A view that comes back narrower or wider shows the line the reader was on, as one resized in place does.
    @Test(arguments: 0..<UInt64(5 * scale))
    func comingBackAtAnotherWidthKeepsTheLine(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let words = (0..<900).map { "w\($0)" }.joined(separator: " ")
        let rig = await Self.makeRig((0..<6).map { TextItem(id: "i\($0)", text: words) })
        defer { rig.detach() }
        rig.scroll(to: rig.controller.layout.totalHeight * CGFloat(rng.int(in: 5..<80)) / 100)
        #expect(await rig.settle() == nil)
        let line = CGPoint(x: 10, y: rig.controller.viewportTop)
        let before = try #require(rig.controller.textPosition(atDocumentPoint: line))
        let width = rng.pick([CGFloat(130), 180, 300, 500])
        rig.detach()
        rig.resize(to: CGSize(width: width, height: 300))
        rig.attach()
        for _ in 0..<2 {
            let top = rig.controller.viewportTop
            let caret = try #require(rig.controller.caretRect(for: before))
            #expect(caret.minY <= top && top < caret.maxY, "\(before) is at \(caret), the view at \(top)")
            #expect(await rig.settle() == nil)
        }
    }

    /// Dragging the edge of the window changes the width many times, and the line the reader was on stays through all of them.
    @Test(arguments: 0..<UInt64(4 * scale))
    func draggingTheWindowsEdgeKeepsTheLine(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let words = (0..<900).map { seed.isMultiple(of: 2) ? "w\($0)" : "مرحبا\($0)" }.joined(separator: " ")
        let rig = await Self.makeRig((0..<3).map { TextItem(id: "i\($0)", text: words) })
        defer { rig.detach() }
        let controller = rig.controller
        rig.scroll(to: controller.layout.totalHeight * CGFloat(rng.int(in: 5..<80)) / 100)
        #expect(await rig.settle() == nil)
        let index = try #require(controller.layout.indices(overlapping: rig.visibleRect).first)
        func line() -> (character: Int, top: CGFloat)? {
            controller.textLine(at: controller.viewportTop - controller.layout.frame(forItemAt: index).minY, inItem: "i\(index)")
        }
        let before = try #require(line())
        for width in Array(stride(from: 224, to: 600, by: 12)) + Array(stride(from: 588, to: 130, by: -12)) {
            rig.resize(to: CGSize(width: CGFloat(width), height: 300))
            let now = line()
            #expect(now?.top == controller.lineTop(of: before.character, inItem: "i\(index)"), "\(before) became \(now as Any) at \(width)")
        }
    }

    /// A new text size keeps the line the reader was on, also one that comes while the view is away.
    @Test(arguments: 0..<UInt64(6 * scale))
    func aNewTextSizeKeepsTheLine(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let words = (0..<900).map { "w\($0)" }.joined(separator: " ")
        let rig = await Self.makeRig((0..<6).map { ThemedItem(id: "i\($0)", text: words) })
        defer { rig.detach() }
        let controller = rig.controller
        rig.scroll(to: controller.layout.totalHeight * CGFloat(rng.int(in: 5..<80)) / 100)
        #expect(await rig.settle() == nil)
        let index = try #require(controller.layout.indices(overlapping: rig.visibleRect).first)
        func top() -> CGFloat { controller.viewportTop - controller.layout.frame(forItemAt: index).minY }
        let line = try #require(controller.textLine(at: top(), inItem: "i\(index)"))
        let isAway = seed % 3 == 2
        if isAway { rig.detach() }
        rig.setTextSize(rng.int(in: 1..<3))
        if isAway { rig.attach() }
        for _ in 0..<2 {
            let now = controller.textLine(at: top(), inItem: "i\(index)")
            #expect(now?.top == controller.lineTop(of: line.character, inItem: "i\(index)"), "\(line) became \(now as Any)")
            #expect(await rig.settle() == nil)
        }
    }

    /// In a row without text, the reader keeps their share of it when its height changes. Between two pixels, the rows
    /// would be blurred.
    @Test func aRowThatChangesItsHeightStaysOnWholePixels() async {
        let rig = await Self.makeRig((0..<4).map { GrowingRow(id: "i\($0)") })
        defer { rig.detach() }
        rig.scroll(to: 77)
        for version in 1..<5 {
            rig.controller.setTheme(version, version: version)
            #expect(await rig.settle() == nil)
            let pixels = rig.controller.viewportTop * rig.view.scale
            #expect(pixels > 77 && pixels == pixels.rounded())
        }
    }

    /// A saved place reopens in a new list at the line the reader was on, also at another width, and at the same width at
    /// the same point.
    @Test(arguments: 0..<UInt64(5 * scale))
    func aSavedPlaceReopensAtItsLine(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let words = (0..<900).map { "w\($0)" }.joined(separator: " ")
        let items = (0..<6).map { TextItem(id: "i\($0)", text: words, insets: DisplayEdgeInsets(horizontal: 0, vertical: 30)) }
        let rig = await Self.makeRig(items)
        defer { rig.detach() }
        rig.scroll(to: rig.controller.layout.totalHeight * CGFloat(rng.int(in: 5..<80)) / 100)
        #expect(await rig.settle() == nil)
        let place = try #require(rig.controller.savedPlace())
        let line = CGPoint(x: 10, y: rig.controller.viewportTop)
        let before = try #require(rig.controller.textPosition(atDocumentPoint: line))
        for width in [rng.pick([CGFloat(130), 180, 300, 500]), 220] {
            let controller = DisplayController(configuration: rig.controller.configuration)
            controller.setItems(items)
            controller.restoreSavedPlace(place)
            let reopened = HostRig(controller: controller, size: CGSize(width: width, height: 300))
            defer { reopened.detach() }
            #expect(await reopened.settle() == nil)
            let caret = try #require(controller.caretRect(for: before))
            let distance = max(caret.minY - controller.viewportTop, controller.viewportTop - caret.maxY)
            #expect(distance <= 30, "\(before) is at \(caret), the view at \(controller.viewportTop), \(width) wide")
            let again = try #require(controller.savedPlace())
            if width == 220 { #expect(again.anchorID == place.anchorID && abs(again.offsetIntoItem - place.offsetIntoItem) < 0.5) }
        }
    }

    /// An item that is taller than its estimate is measured before the place in it is shown, or the next one would be.
    @Test
    func aSavedPlaceIsInItsItem() throws {
        let controller = DisplayController(configuration: DisplayConfiguration())
        controller.attach(FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 100, height: 300))))
        controller.setItems((0..<9).map { GrowingRow(id: "\($0)", estimate: 50) })
        let place = DisplaySavedPlace(anchorID: "2", offsetIntoItem: 300, groupID: "2", offsetIntoGroup: 300)
        let top = try #require(controller.offset(for: place))
        #expect(controller.layout.index(at: CGPoint(x: 50, y: top)) == 2)
    }

    /// Scrolling to an item shows its top, or as near as the end allows, however wrong the heights above it still are, and
    /// scrolling to the end shows that. So it does when the view is folded before or on the way.
    @Test(arguments: 0..<UInt64(5 * scale))
    func scrollingToAnItemShowsItsTop(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: rng.chance(50) ? .bottomPinned : .default))
        let tail = LazyPlaceholderItem(
            id: "tail", groupID: "tail", sourceText: "", expandedParts: (0..<20).map { "part \($0)" }, estimated: 10)
        let estimate = rng.pick([50, 800] as [CGFloat])
        controller.setItems((0..<400).map { GrowingRow(id: "\($0)", estimate: estimate) } + (rng.chance(50) ? [tail] : []))
        // Before it has a view, before the first screen is shown, or later.
        let when = rng.int(in: 0..<3)
        let first = rng.int(in: 0..<400)
        if when == 0 { controller.scrollToItem("\(first)") }
        let rig = HostRig(controller: controller, size: CGSize(width: 220, height: 300))
        defer { rig.detach() }
        if when == 1 { controller.scrollToItem("\(first)") }
        #expect(await rig.settle() == nil)
        if when == 2 { controller.scrollToItem("\(first)") }
        for target in [first, rng.int(in: 0..<400), nil, rng.int(in: 390..<400), 0, 399, 0, nil] {
            let folds = rng.int(in: 0..<4)
            if folds == 0 { rig.resize(to: CGSize(width: 220, height: 0)) }
            if let target, target != first { controller.scrollToItem("\(target)", offset: 7) }
            if target == nil { controller.jumpToEnd() }
            if folds == 1 { rig.resize(to: CGSize(width: 220, height: 0)) }
            if folds < 2 { rig.resize(to: CGSize(width: 220, height: 300)) }
            #expect(await rig.settle() == nil)
            let end = controller.endTop(try #require(rig.view.viewport))
            let top = target.map { controller.layout.frame(forItemAt: $0).minY + ($0 == first ? 0 : 7) } ?? end
            #expect(abs(controller.viewportTop - min(top, end)) < 1, "to \(target ?? -1), asked at \(when), folds \(folds): \(controller.viewportTop) for \(top), end \(end)")
            #expect(controller.isFollowing == (controller.configuration.scrollBehavior.pinsToEnd && controller.isEndVisible))
        }
        let place = controller.viewportTop
        controller.scrollToItem("gone")
        #expect(controller.viewportTop == place)
    }

    /// `scrollToItem` with `.top`, `.center`, and `.bottom` converges on the aligned item even when
    /// initial height estimates are far off, when it or items around it open into others, and whether
    /// called before attach, before reveal, or after.
    @Test(arguments: 0..<24)
    func scrollingToAnItemHonorsAlignment(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let alignments: [DisplayScrollAlignment] = [.top, .center, .bottom]
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: rng.chance(50) ? .bottomPinned : .default))
        let estimate = rng.pick([40, 500] as [CGFloat])
        let hasGroups = rng.chance(50)
        controller.setItems(
            (0..<200).map { index -> any DisplayItem in
                guard hasGroups, index % 3 == 1 else { return GrowingRow(id: "\(index)", estimate: estimate) }
                return GrowingRows(id: "\(index)", estimate: estimate)
            })
        let when = rng.int(in: 0..<3)
        let first = rng.int(in: 0..<200)
        let firstAlignment = rng.pick(alignments)
        if when == 0 { controller.scrollToItem("\(first)", alignment: firstAlignment) }
        let rig = HostRig(controller: controller, size: CGSize(width: 220, height: 300))
        defer { rig.detach() }
        if when == 1 { controller.scrollToItem("\(first)", alignment: firstAlignment) }
        #expect(await rig.settle() == nil)
        if when == 2 { controller.scrollToItem("\(first)", alignment: firstAlignment) }
        #expect(await rig.settle() == nil)

        func expectedTop(for target: Int, alignment: DisplayScrollAlignment, offset: CGFloat, viewport: DisplayViewport)
            -> CGFloat
        {
            let frame = controller.items.indices.filter { controller.items[$0].groupID == "\(target)" }
                .reduce(CGRect.null) { $0.union(controller.layout.frame(forItemAt: $1)) }
            // Where the middle of rows that don't fit in the view is depends on some that weren't laid out yet.
            if alignment == .center, frame.height > viewport.visibleHeight,
                frame.contains(CGPoint(x: 1, y: controller.viewportTop + viewport.visibleHeight / 2))
            {
                return controller.viewportTop
            }
            let base: CGFloat =
                switch alignment {
                case .top: frame.minY
                case .center: frame.midY - viewport.visibleHeight / 2
                case .bottom: frame.maxY - viewport.visibleHeight
                }
            return min(max(0, base + offset), controller.endTop(viewport))
        }

        let initialViewport = try #require(rig.view.viewport)
        #expect(abs(controller.viewportTop - expectedTop(for: first, alignment: firstAlignment, offset: 0, viewport: initialViewport)) < 1)

        for alignment in alignments {
            // The ID of a placeholder is gone once it opened.
            let target = rng.pick((0..<200).filter { controller.index(forItemID: "\($0)") != nil })
            let offset = CGFloat(rng.int(in: -12..<13))
            controller.scrollToItem("\(target)", alignment: alignment, offset: offset)
            #expect(await rig.settle() == nil)
            let viewport = try #require(rig.view.viewport)
            let expected = expectedTop(for: target, alignment: alignment, offset: offset, viewport: viewport)
            #expect(
                abs(controller.viewportTop - expected) < 1,
                "target \(target) alignment \(alignment) offset \(offset): \(controller.viewportTop) vs \(expected)")
        }
    }

    /// A jump made before the first screen decides where that opens, and moves the reader no more after that.
    @Test(arguments: [nil, "100"], [ScrollBehavior.default, .bottomPinned])
    func aJumpBeforeTheFirstScreenHappensOnce(target: String?, behavior: ScrollBehavior) async throws {
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: behavior))
        controller.setItems((0..<200).map { GrowingRow(id: "\($0)", estimate: 50) })
        if let target { controller.scrollToItem(target) } else { controller.jumpToEnd() }
        let rig = HostRig(controller: controller, size: CGSize(width: 220, height: 300))
        defer { rig.detach() }
        #expect(await rig.settle() == nil)
        #expect(controller.viewportTop > 1000)
        rig.scroll(to: 40)
        let place = controller.savedPlace()
        rig.resize(to: CGSize(width: 220, height: 280))
        #expect(await rig.settle() == nil)
        #expect(controller.savedPlace() == place)
        #expect(!controller.isFollowing)
    }

    @Test
    func memoryWarningsDropItemsFarFromTheView() async {
        let rig = await Self.makeRig((0..<400).map { TextItem(id: "r\($0)", text: "row \($0)") })
        defer { rig.detach() }
        let controller = rig.controller
        rig.scroll(to: 6_000)
        _ = await rig.settle()
        controller.storePreparedItem(controller.prepareRequest(forItemAt: 0).prepare())
        #expect(controller.preparedEntry(forItemID: "r0") != nil)
        rig.releaseMemory()
        #expect(controller.preparedEntry(forItemID: "r0") == nil)
        let visible = controller.layout.indices(overlapping: rig.visibleRect)
        #expect(visible.allSatisfy { controller.preparedEntry(forItemAt: $0) != nil })
        #expect(rig.snapshot().structure.contains { $0.hasPrefix("item") })
    }

    /// Old rows dropped from the start, up to one that is partly on screen, leave the reader at the first
    /// row that stays. Rows put in their place count as what was read.
    @Test(arguments: [0, 1, 100])
    func droppingTheStartKeepsWhatStays(added: Int) async {
        let count = CountedItem.Count()
        let rows = (0..<200).map { CountedItem(id: "r\($0)", count: count) }
        let new = (0..<added).map { CountedItem(id: "new\($0)", count: count) }
        for replacesAll in [false, true] {
            let rig = await Self.makeRig(rows)
            defer { rig.detach() }
            rig.scroll(to: 990)
            _ = await rig.settle()
            if replacesAll { rig.controller.setItems(new + rows[50...]) } else { rig.controller.replaceItems(0..<50, with: new) }
            #expect(await rig.settle() == nil)
            #expect(rig.visibleRect.minY == min(990, CGFloat(added) * 20))
        }
    }

    /// A reload while the view is away can put the edge of a new row at its top. The list must not take
    /// that row, which the reader never saw, for the place to keep once the row gets its real height.
    @Test func aRowThatPeeksInAfterAReloadDoesNotTakeThePlace() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: ColumnsLayout(columns: 1, rowSpacing: 6, inset: 10)))
        let rig = HostRig(controller: controller, size: CGSize(width: 420, height: 420))
        defer { rig.detach() }
        let rows = (0..<40).map { TestTextItem(id: "r\($0)", text: "row \($0)") }
        controller.setItems(rows)
        #expect(await rig.settle() == nil)
        let sizes = rows.indices.map { (rows[$0].id, controller.layout.size(at: $0)) }
        rig.detach()
        controller.setItems([])
        controller.setItems(
            [TestTextItem(id: "new", text: String(repeating: "much taller than its estimate ", count: 40))] + rows,
            measuredSizes: Dictionary(uniqueKeysWithValues: sizes))
        rig.attach()
        #expect(await rig.settle() == nil)
        #expect(abs(controller.layout.frame(forItemAt: 1).minY - controller.viewportTop - 10) < 1)
    }

    /// A wide view can show all of a code block, or more of its end than the reader had scrolled to. Narrow
    /// again, the block is back where the reader left it, whether or not it was in view meanwhile.
    @Test(arguments: [false, true])
    func aCodeBlockKeepsItsOffsetThroughAResize(leavesView: Bool) async {
        let count = CountedItem.Count()
        let code = WideCodeTestItem(id: "code", code: String(repeating: "x", count: 60))
        let rig = await Self.makeRig([code] + (0..<200).map { CountedItem(id: "r\($0)", count: count) })
        defer { rig.detach() }
        rig.scrollCode(to: 200)
        if leavesView { rig.scroll(to: 3_000) }
        #expect(await rig.settle() == nil)
        rig.resize(to: CGSize(width: 420, height: 300))
        rig.scroll(to: 0)
        #expect(await rig.settle() == nil)
        #expect((rig.view.scrollableRegions["code"]?.scrollX ?? 200) < 200)
        rig.resize(to: CGSize(width: 220, height: 300))
        #expect(await rig.settle() == nil)
        #expect(rig.view.scrollableRegions["code"]?.scrollX == 200)
    }

    /// A view keeps its place while it is folded shut, out of its window, or moved to another one,
    /// whatever changes meanwhile.
    @Test(arguments: ["folded", "detached", "moved"])
    func aViewThatComesBackKeepsItsPlace(way: String) async {
        let count = CountedItem.Count()
        let rig = await Self.makeRig((0..<200).map { CountedItem(id: "r\($0)", count: count) })
        defer { rig.detach() }
        rig.scroll(to: 990)
        _ = await rig.settle()
        let size = rig.visibleRect.size
        switch way {
        case "folded": rig.resize(to: CGSize(width: size.width, height: 0))
        case "detached": rig.detach()
        default: rig.moveToNewWindow()
        }
        rig.controller.replaceItems(0..<0, with: (0..<30).map { CountedItem(id: "new\($0)", count: count) })
        #expect(rig.controller.savedPlace()?.anchorID == "r49")
        switch way {
        case "folded": rig.resize(to: size)
        case "detached": rig.attach()
        default: break
        }
        #expect(await rig.settle() == nil)
        #expect(rig.visibleRect.minY == 1_590)
    }

    /// A view that gets taller prepares the screens around it as if it had opened that tall.
    @Test
    func aTallerViewPreparesMore() async {
        let count = CountedItem.Count()
        let rig = await Self.makeRig((0..<400).map { CountedItem(id: "r\($0)", count: count) })
        defer { rig.detach() }
        func ready() -> Int { rig.controller.items.count { rig.controller.preparedEntry(forItemID: $0.id) != nil } }
        let width = rig.visibleRect.width
        rig.resize(to: CGSize(width: width, height: 100))
        #expect(await rig.settle() == nil)
        rig.resize(to: CGSize(width: width, height: 900))
        #expect(await rig.settle() == nil)
        #expect(ready() >= 45 * 3)
        // A small step plans nothing anew.
        rig.scroll(to: 2_000)
        #expect(await rig.settle() == nil)
        let planned = rig.controller.lastScheduledTop
        rig.scroll(to: 2_010)
        #expect(await rig.settle() == nil)
        #expect(rig.controller.viewportTop == 2_010 && rig.controller.lastScheduledTop == planned)
    }

    /// A row above that turns out much taller than its estimate doesn't push away what is shown, also in a
    /// list too short to scroll to it at first.
    @Test
    func rowsStayWhenOneAboveIsMeasured() async {
        let rig = await Self.makeRig()
        defer { rig.detach() }
        let tall = TextItem(id: "tall", text: (0..<120).map { "Line \($0)" }.joined(separator: "\n"))
        rig.controller.replaceItems(0..<0, with: [tall])
        #expect(await rig.settle() == nil)
        #expect(rig.controller.layout.frame(forItemAt: 0).height > 1_500)
        #expect(rig.visibleRect.contains(rig.controller.layout.frame(forItemAt: 1)))
    }

    /// Sizes from another width or theme are estimates too, so a row above that is measured again doesn't
    /// push away what is shown.
    @Test(arguments: [true, false])
    func rowsStayWhenOneAboveIsMeasuredAgain(isResize: Bool) async {
        let rig = await Self.makeRig((0..<60).map { GrowingRow(id: "r\($0)") })
        defer { rig.detach() }
        let controller = rig.controller
        rig.scroll(to: controller.layout.frame(forItemAt: 30).minY)
        #expect(await rig.settle() == nil)
        // Offscreen work is applied between turns, so the rows above keep their old sizes until then.
        if isResize {
            rig.resize(to: CGSize(width: 150, height: 300))
        } else {
            controller.setTheme("wide", version: controller.appearance.themeVersion + 1)
            rig.layOut()
        }
        let shown = controller.layout.indices(overlapping: rig.visibleRect)[0]
        #expect(controller.preparedEntry(forItemAt: shown - 1).map { $0.key != controller.currentKey(forItemAt: shown - 1) } == true)
        rig.scroll(to: controller.layout.frame(forItemAt: shown).minY - 100)
        rig.layOut()
        #expect(abs(controller.layout.frame(forItemAt: shown).minY - rig.visibleRect.minY - 100) < 1)
    }

    /// A row the reader sees keeps its place when it is measured for a new theme, whichever comes first.
    @Test(arguments: [[30], [30, 31], [31]])
    func rowsInViewStayWhenTheyAreMeasuredAgain(stored: [Int]) async {
        let rig = await Self.makeRig((0..<60).map { GrowingRow(id: "r\($0)") })
        defer { rig.detach() }
        let controller = rig.controller
        rig.scroll(to: controller.layout.frame(forItemAt: 30).minY)
        #expect(await rig.settle() == nil)
        controller.updating {
            controller.setTheme("wide", version: controller.appearance.themeVersion + 1)
            for index in stored { controller.storePreparedItem(controller.prepareRequest(forItemAt: index).prepare()) }
        }
        #expect(await rig.settle() == nil)
        #expect(abs(controller.layout.frame(forItemAt: 30).minY - rig.visibleRect.minY) < 1)
    }

    /// Opening and jumping around a long document prepares only what is near the view, and a document at
    /// rest does nothing. Which rows doesn't depend on the machine. How often does a little: the frame prepares
    /// what is in view without waiting for the queue, and the queue what no frame has put in place yet.
    @Test
    func workStaysNearTheView() async {
        let count = CountedItem.Count()
        let rig = await Self.makeRig((0..<50_000).map { CountedItem(id: "r\($0)", count: count) })
        defer { rig.detach() }
        func taken() -> [String: Int] { count.prepared.withLock { exchange(&$0, with: [:]) } }
        let rowsPerScreen = Int(rig.visibleRect.height / 20)
        let limit = rowsPerScreen * 7 + 1
        func check(_ taken: [String: Int]) {
            #expect((rowsPerScreen...limit).contains(taken.count))
            #expect(taken.values.reduce(0, +) <= limit * 3)
        }
        check(taken())
        for top in [500_000, 499_000, 200_000, 990_000] as [CGFloat] {
            rig.scroll(to: top)
            #expect(await rig.settle() == nil)
            check(taken())
        }
        #expect(!rig.controller.desiredFrameUpdates)
        rig.scroll(to: 989_990)
        #expect(await rig.settle() == nil)
        #expect(taken().values.reduce(0, +) <= 2)
    }

    @Test
    func aStreamedRowIsPreparedOnce() async {
        let count = CountedItem.Count()
        let rig = await Self.makeRig((0..<100).map { CountedItem(id: "r\($0)", count: count) })
        defer { rig.detach() }
        count.prepared.withLock { $0 = [:] }
        for revision in 1...20 {
            rig.controller.updateItems([(3, CountedItem(id: "r3", count: count, revision: revision))])
            #expect(await rig.settle() == nil)
        }
        #expect(count.prepared.withLock { $0 } == ["r3": 20])
    }

    #if os(macOS)
        /// Rows shorter than their estimates can bring one into view that was too far away to be measured. The
        /// place saved then is the one the view keeps once that row has its real height. UIKit measures all of them
        /// later, in one pass.
        @Test
        func thePlaceSavedAfterAnEditIsTheOneKept() async throws {
            let count = CountedItem.Count()
            let tall = (0..<10).map { TestTextItem(id: "t\($0)", text: String(repeating: "much taller than its estimate ", count: 40)) }
            let short = (0..<3).map { TextItem(id: "s\($0)", text: String(repeating: "i", count: 200)) }
            let rig = await Self.makeRig(tall + (0..<400).map { CountedItem(id: "r\($0)", count: count) })
            defer { rig.detach() }
            rig.scroll(to: rig.controller.layout.totalHeight - 400)
            #expect(await rig.settle() == nil)
            rig.controller.setItems(tall + short)
            let place = try #require(rig.controller.savedPlace())
            #expect(await rig.settle() == nil)
            #expect(rig.controller.offset(for: place) == rig.controller.viewportTop)
        }
    #endif
}
