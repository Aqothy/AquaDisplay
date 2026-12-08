import CoreGraphics
import Foundation
import Testing

#if os(macOS)
    import AppKit
#endif

@testable import AquaDisplay

struct WaterfallLayoutTests {
    @Test func adaptiveAndFixedColumnMetricsComputeExactWidths() {
        let adaptive = WaterfallLayout(
            columns: .adaptive(minimumWidth: 180), columnSpacing: 12, rowSpacing: 12,
            insets: DisplayEdgeInsets(all: 12))
        // 390 - 24 = 366 available. (366 + 12) / (180 + 12) = 1.96 -> 1 column of 366.
        #expect(adaptive.columnMetrics(for: 390) == (1, 366))
        // 420 - 24 = 396 available. (396 + 12) / 192 = 2.125 -> 2 columns of floor((396 - 12) / 2) = 192.
        #expect(adaptive.columnMetrics(for: 420) == (2, 192))
        // 1024 - 24 = 1000 available. (1000 + 12) / 192 = 5.27 -> 5 columns of floor((1000 - 48) / 5) = 190.
        #expect(adaptive.columnMetrics(for: 1_024) == (5, 190))

        let fixed = WaterfallLayout(
            columns: .fixed(2), columnSpacing: 10, rowSpacing: 8,
            insets: DisplayEdgeInsets(horizontal: 16, vertical: 10))
        // 390 - 32 = 358 available; 2 columns -> (358 - 10) / 2 = 174.
        #expect(fixed.columnMetrics(for: 390) == (2, 174))
    }

    @Test func shortestColumnPlacementBalancesColumnsAndRespectsSpacing() {
        var layout = WaterfallLayout(
            columns: .fixed(3), columnSpacing: 10, rowSpacing: 8,
            insets: DisplayEdgeInsets(top: 12, leading: 16, bottom: 20, trailing: 16))
        layout.setViewportWidth(352)  // 352 - 32 - 20 = 300 -> 3 cols of 100
        #expect(layout.columnWidth == 100)

        let heights: [CGFloat] = [120, 60, 90, 40, 50]
        layout.replaceSizes(in: 0..<0, with: heights.map { CGSize(width: 100, height: $0) })

        // First row fills columns 0, 1, 2 left-to-right at y = 12.
        #expect(layout.frame(forItemAt: 0) == CGRect(x: 16, y: 12, width: 100, height: 120))
        #expect(layout.frame(forItemAt: 1) == CGRect(x: 126, y: 12, width: 100, height: 60))
        #expect(layout.frame(forItemAt: 2) == CGRect(x: 236, y: 12, width: 100, height: 90))

        // Item 3 goes into shortest column (col 1: 12 + 60 + 8 = 80).
        #expect(layout.frame(forItemAt: 3) == CGRect(x: 126, y: 80, width: 100, height: 40))
        // Col bottoms now: [140, 128, 110] -> item 4 goes into col 2 at y = 110.
        #expect(layout.frame(forItemAt: 4) == CGRect(x: 236, y: 110, width: 100, height: 50))
        // Tallest column is col 2: 110 + 50 = 160 + bottom inset 20 = 180.
        #expect(layout.contentSize == CGSize(width: 352, height: 180))
    }

    @Test(arguments: 0..<4)
    func overlapQueriesAndHitTestsMatchLinearScanWithExtremeTallCards(seed: UInt64) {
        var rng = TestRNG(seed: 0xAA7E_F001 ^ seed)
        let cols = [2, 3, 4, 5][Int(seed)]
        var layout = WaterfallLayout(
            columns: .fixed(cols), columnSpacing: 12, rowSpacing: 10,
            insets: DisplayEdgeInsets(all: 14))
        layout.setViewportWidth(800)

        var heights: [CGFloat] = []
        for i in 0..<600 {
            // Mix normal cards with occasional very tall banner/pin cards to stress prefixMaxBottom.
            let h: CGFloat = i.isMultiple(of: 37) ? 1_400 : CGFloat(rng.int(in: 40..<280))
            heights.append(h)
        }
        let colW = layout.columnWidth
        layout.replaceSizes(in: 0..<0, with: heights.map { CGSize(width: colW, height: $0) })

        // Monotonic minY invariant required by binary search.
        for i in 1..<layout.count {
            #expect(layout.frame(forItemAt: i).minY >= layout.frame(forItemAt: i - 1).minY)
        }

        // Spatial overlap queries match brute-force linear scan exactly.
        let maxY = max(1, Int(layout.contentSize.height))
        for _ in 0..<80 {
            let y = CGFloat(rng.int(in: 0..<maxY))
            let h = CGFloat(rng.int(in: 10..<600))
            let rect = CGRect(x: 0, y: y, width: 800, height: h)
            let fast = layout.indices(overlapping: rect)
            let brute = (0..<layout.count).filter { layout.frame(forItemAt: $0).intersects(rect) }
            #expect(fast == brute)
        }

        // Exact 2D hit-test hits the center of every sampled card and misses gutters.
        for _ in 0..<60 {
            let idx = rng.int(in: 0..<layout.count)
            let frame = layout.frame(forItemAt: idx)
            #expect(layout.index(at: CGPoint(x: frame.midX, y: frame.midY)) == idx)
        }
        #expect(layout.index(at: CGPoint(x: 2, y: 2)) == nil)

        // Closest-item query matches brute-force minimum Euclidean distance across insets, gutters,
        // and empty gaps below shorter columns.
        let probes: [CGPoint] =
            [
                CGPoint(x: 750, y: 2),
                CGPoint(x: 750, y: layout.contentSize.height + 100),
                CGPoint(x: 10, y: layout.contentSize.height / 2),
            ]
            + (0..<40).map { _ in
                CGPoint(
                    x: CGFloat(rng.int(in: 0..<820)),
                    y: CGFloat(rng.int(in: 0..<(maxY + 100))))
            }
        for pt in probes {
            guard let fast = layout.indexClosest(to: pt),
                let bestDist = (0..<layout.count).map({ i -> CGFloat in
                    let f = layout.frame(forItemAt: i)
                    let dx = max(f.minX - pt.x, 0, pt.x - f.maxX)
                    let dy = max(f.minY - pt.y, 0, pt.y - f.maxY)
                    return dx * dx + dy * dy
                }).min()
            else {
                Issue.record("expected non-empty layout for closest-item probe")
                continue
            }
            let chosenFrame = layout.frame(forItemAt: fast)
            let dx = max(chosenFrame.minX - pt.x, 0, pt.x - chosenFrame.maxX)
            let dy = max(chosenFrame.minY - pt.y, 0, pt.y - chosenFrame.maxY)
            #expect(abs((dx * dx + dy * dy) - bestDist) < 0.001)
        }
    }

    @Test func appendSpliceAndSizeUpdateMatchFreshRebuild() {
        var layout = WaterfallLayout(
            columns: .fixed(3), columnSpacing: 8, rowSpacing: 8,
            insets: DisplayEdgeInsets(all: 8))
        layout.setViewportWidth(600)

        var heights = (0..<20).map { CGFloat(50 + ($0 % 5) * 30) }
        layout.replaceSizes(in: 0..<0, with: heights.map { CGSize(width: 100, height: $0) })

        // Pure append fast path.
        let moreHeights = (20..<45).map { CGFloat(40 + ($0 % 7) * 25) }
        layout.replaceSizes(in: 20..<20, with: moreHeights.map { CGSize(width: 100, height: $0) })
        heights.append(contentsOf: moreHeights)

        // Size update + mid-list splice.
        layout.setSizes([(5, CGSize(width: 100, height: 320))])
        heights[5] = 320
        layout.replaceSizes(in: 10..<13, with: [CGSize(width: 100, height: 180)])
        heights.replaceSubrange(10..<13, with: [180])

        var rebuilt = WaterfallLayout(
            columns: .fixed(3), columnSpacing: 8, rowSpacing: 8,
            insets: DisplayEdgeInsets(all: 8))
        rebuilt.setViewportWidth(600)
        rebuilt.replaceSizes(in: 0..<0, with: heights.map { CGSize(width: 100, height: $0) })

        #expect(layout.contentSize == rebuilt.contentSize)
        #expect(layout.count == rebuilt.count)
        for i in 0..<layout.count {
            #expect(layout.frame(forItemAt: i) == rebuilt.frame(forItemAt: i))
        }
    }

    @MainActor
    @Test func controllerAndLayoutSwitchingWorkBetweenListAndWaterfall() async throws {
        let waterfall = WaterfallLayout(
            columns: .fixed(2), columnSpacing: 12, rowSpacing: 12,
            insets: DisplayEdgeInsets(all: 12))
        let controller = DisplayController(
            configuration: DisplayConfiguration(layout: waterfall, laysOutItems: true))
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

    @MainActor
    @Test func reviewRegressionsResizeFollowSameConstraintSetLayoutAnd2DSelection() async throws {
        // 1. Bottom-pinned shrink on resize (2 -> 3 adaptive columns at same itemWidth 192) must
        //    keep following end, not emit .awayFromEnd, and preserve measured sizes.
        let adaptive = WaterfallLayout(
            columns: .adaptive(minimumWidth: 180), columnSpacing: 12, rowSpacing: 12,
            insets: DisplayEdgeInsets(all: 12))
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: adaptive, laysOutItems: true, scrollBehavior: .bottomPinned))
        var readerScrollCount = 0
        controller.onReaderScroll = { (_: ScrollFollowPolicy.ReaderScroll) in readerScrollCount += 1 }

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
        let prevHeight = host.documentHeight

        // Widen 420 (2 cols of 192) -> 624 (3 cols of 192): same itemWidth, shorter total height.
        host.viewport = DisplayViewport(size: CGSize(width: 624, height: 300))
        controller.viewportDidChange()
        #expect(controller.isFollowing)
        #expect(readerScrollCount == 0)
        #expect(host.documentHeight < prevHeight)
        #expect(controller.hasMeasuredSizes)

        // 2. setLayout with identical item constraint must keep prepared sizes instead of
        //    re-reverting to estimated sizes.
        let preparedHeight = controller.layout.frame(forItemAt: 23).height
        #expect(controller.preparedEntry(forItemAt: 23)?.height == preparedHeight)
        var updatedWaterfall = adaptive
        updatedWaterfall.rowSpacing = 24
        controller.setLayout(updatedWaterfall)
        #expect(controller.layout.frame(forItemAt: 23).height == preparedHeight)
        #expect(controller.hasMeasuredSizes)

        // 3. Multi-column columnSelectionRects across endpoints in the same column must include
        //    intermediate columns, and offscreen endpoints must not tag middle cards as handles.
        let rectsBottom = controller.columnSelectionRects(
            from: TextPosition(itemID: "c20", offset: 0),
            to: TextPosition(itemID: "c23", offset: 4))
        let distinctXs = Set(rectsBottom.map { Int($0.rect.minX.rounded()) })
        #expect(distinctXs.count == 3)

        let partial = DisplayController(
            configuration: DisplayConfiguration(
                layout: WaterfallLayout(columns: .fixed(2)), laysOutItems: false))
        partial.setViewportWidth(436)
        let partialItems = (0..<4).map { TestTextItem(id: "p\($0)", text: "Card \($0)") }
        partial.setItems(partialItems)
        let partialConstraint = partial.itemConstraint(forViewportWidth: 436)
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

        // 4. Transient zero-item-width viewport before real width still applies rememberedSizes.
        let seeded = DisplayController(
            configuration: DisplayConfiguration(
                layout: ListLayout(maxWidth: 760, horizontalPadding: 16), laysOutItems: false))
        let seededItems: [any DisplayItem] = [TestTextItem(id: "s0", text: "Seeded")]
        seeded.setItems(seededItems)
        seeded.seedMeasuredSizes(
            DisplayMeasuredSizes(
                width: 368, themeVersion: seeded.appearance.themeVersion,
                itemSizes: ["s0": CGSize(width: 368, height: 145)], groupSizes: [:]))
        seeded.setViewportWidth(16)  // itemWidth == 0
        seeded.setViewportWidth(400)  // itemWidth == 368
        #expect(seeded.layout.frame(forItemAt: 0).height == 145)
    }

    #if os(macOS)
        @MainActor
        @Test func macDocumentViewMountsWaterfallCardsIn2DColumnsAndSelectsText() async throws {
            let waterfall = WaterfallLayout(
                columns: .fixed(2), columnSpacing: 16, rowSpacing: 12,
                insets: DisplayEdgeInsets(all: 16))
            let controller = DisplayController(
                configuration: DisplayConfiguration(layout: waterfall, laysOutItems: true))
            let items: [any DisplayItem] = (0..<6).map {
                TestTextItem(id: "p\($0)", text: "Product \($0)")
            }
            controller.setItems(items)

            let size = NSSize(width: 500, height: 400)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
            let document = DisplayDocumentView(controller: controller)
            scrollView.documentView = document
            window.contentView = scrollView
            window.layoutIfNeeded()

            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            withExtendedLifetime(window) {
                document.needsLayout = true
                document.layoutSubtreeIfNeeded()
                let sublayers = document.subviews.first?.layer?.sublayers ?? []
                let distinctXs = Set(sublayers.map { Int($0.frame.minX.rounded()) })
                #expect(distinctXs.count == 2)

                document.selectAll(nil)
                #expect(controller.selectedText().contains("Product 0"))
                #expect(controller.selectedText().contains("Product 5"))
            }
        }
    #endif

    @Test func partialSetSizesAndSplicesMatchFreshRebuild() {
        var rng = UInt64(0x517C_C1B7_2722_0A95)
        func nextInt(_ upper: Int) -> Int {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((rng >> 33) % UInt64(upper))
        }

        var incremental = WaterfallLayout(
            columns: .fixed(3), columnSpacing: 12, rowSpacing: 10, insets: DisplayEdgeInsets(all: 16))
        incremental.setViewportWidth(640)
        var sizes = (0..<60).map { _ in CGSize(width: 180, height: CGFloat(30 + nextInt(180))) }
        incremental.replaceSizes(in: 0..<0, with: sizes)

        for step in 0..<25 {
            if step.isMultiple(of: 2) {
                var updates: [(index: Int, size: CGSize)] = []
                for _ in 0..<(1 + nextInt(4)) {
                    let idx = nextInt(sizes.count)
                    let newSize = CGSize(width: 180, height: CGFloat(25 + nextInt(220)))
                    sizes[idx] = newSize
                    updates.append((idx, newSize))
                }
                incremental.setSizes(updates)
            } else {
                let start = nextInt(sizes.count + 1)
                let removeCount = nextInt(min(6, sizes.count - start) + 1)
                let addCount = nextInt(6)
                let added = (0..<addCount).map { _ in CGSize(width: 180, height: CGFloat(25 + nextInt(200))) }
                sizes.replaceSubrange(start..<(start + removeCount), with: added)
                incremental.replaceSizes(in: start..<(start + removeCount), with: added)
            }

            var fresh = WaterfallLayout(
                columns: .fixed(3), columnSpacing: 12, rowSpacing: 10, insets: DisplayEdgeInsets(all: 16))
            fresh.setViewportWidth(640)
            fresh.replaceSizes(in: 0..<0, with: sizes)

            #expect(incremental.count == fresh.count)
            #expect(incremental.contentSize == fresh.contentSize)
            for i in 0..<fresh.count {
                #expect(incremental.frame(forItemAt: i) == fresh.frame(forItemAt: i))
            }
        }
    }
}
