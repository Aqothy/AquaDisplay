import CoreGraphics
import Foundation
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

@MainActor
struct DisplayControllerTests {
    @Test func followStateTransitions() {
        var follow = FollowState()
        #expect(follow.isFollowing)
        follow.note(.awayFromEnd)
        #expect(!follow.isFollowing)
        follow.noteEndVisible(true)
        #expect(!follow.isFollowing)
        follow.note(.reachedEnd)
        #expect(follow.isFollowing)
        follow.noteExpansion()
        #expect(!follow.isFollowing)
        follow.noteEndVisible(true)
        #expect(follow.isFollowing)
    }

    @Test func scrollFollowPolicyClassifiesReaderMoves() {
        #expect(
            ScrollFollowPolicy.readerScroll(from: 100, to: 100.2, endTop: 500, isNearBottom: false)
                == nil)
        #expect(
            ScrollFollowPolicy.readerScroll(from: 500, to: 420, endTop: 500, isNearBottom: false)
                == .awayFromEnd)
        #expect(
            ScrollFollowPolicy.readerScroll(from: 420, to: 490, endTop: 500, isNearBottom: true)
                == .reachedEnd)
        #expect(
            ScrollFollowPolicy.readerScroll(from: 520, to: 500, endTop: 500, isNearBottom: true)
                == nil)
    }

    // A splice can only remove items in its range, so capturing fallbacks for just that range must
    // resolve exactly like capturing every item above the anchor.
    @Test func spliceReadingPlaceResolvesLikeFullFallbackCapture() {
        var rng = TestRNG(seed: 0x1E6E_D115)
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        var next = 0
        func makeItems(_ count: Int, group: String? = nil) -> [TestTextItem] {
            (0..<count).map { _ in
                next += 1
                return TestTextItem(id: "r\(next)", text: "", groupID: group ?? "src-\(next / 3)")
            }
        }
        func sizes(_ items: [TestTextItem]) -> [String: CGSize] {
            Dictionary(
                uniqueKeysWithValues: items.map {
                    ($0.id, CGSize(width: 400, height: CGFloat(rng.int(in: 1..<400))))
                })
        }
        let initial = makeItems(60)
        controller.setItems(initial, measuredSizes: sizes(initial))

        for step in 0..<400 {
            let count = controller.items.count
            let start = rng.int(in: 0..<(count + 1))
            let range = start..<(start + rng.int(in: 0..<(min(6, count - start) + 1)))
            let added = makeItems(rng.int(in: 0..<6), group: "src-\(rng.int(in: 0..<30))")
            let top = CGFloat(rng.int(in: 0..<max(1, Int(controller.layout.contentSize.height))))
            let narrowed = controller.readingPlace(atViewportTop: top, replacingRange: range)
            let full = controller.readingPlace(atViewportTop: top)
            controller.replaceItems(range, with: added, sizes: sizes(added))
            #expect(
                narrowed.flatMap { controller.offset(for: $0) } == full.flatMap { controller.offset(for: $0) },
                "step \(step)")
        }
    }

    @Test func bottomAnchoredChatFollowsEndAndPreservesReadingPlaceOnPrepend() {
        let config = DisplayConfiguration(
            layout: ListLayout(maxWidth: 760, horizontalPadding: 16),
            laysOutItems: false,
            scrollBehavior: .bottomPinned)
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 640, height: 300)))
        let initial = (0..<20).map { TestTextItem(id: "i\($0)", text: "Message \($0)") }
        controller.setItems(
            initial,
            measuredSizes: Dictionary(
                uniqueKeysWithValues: initial.map { ($0.id, CGSize(width: 608, height: 50)) }))
        controller.attach(host)

        #expect(host.isContentVisible)
        #expect(host.viewportTop == 700)
        #expect(controller.isFollowing)

        // Scroll up to read message i5 at y=265 (15 pt into i5).
        host.simulateReaderScroll(to: 265, controller: controller)
        #expect(!controller.isFollowing)

        // Prepend 4 older items of 50 pt each -> document grows by 200 pt above reader.
        let older = (0..<4).map { TestTextItem(id: "old\($0)", text: "Older \($0)") }
        controller.replaceItems(
            0..<0, with: older,
            sizes: Dictionary(
                uniqueKeysWithValues: older.map { ($0.id, CGSize(width: 608, height: 50)) })
        )
        #expect(host.viewportTop == 465)

        // Grow item i0 above reader from 50 -> 130 (+80 pt).
        controller.setSizes(["i0": CGSize(width: 608, height: 130)])
        #expect(host.viewportTop == 545)
    }

    @Test func setItemsForgetsHeightsOfChangedAndRemovedEvictedItems() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setItems(["same", "changed", "removed"].map { TestTextItem(id: $0, text: $0) })
        controller.measuredItemSizes = [
            "same": CGSize(width: 600, height: 10),
            "changed": CGSize(width: 600, height: 20),
            "removed": CGSize(width: 600, height: 30),
        ]
        controller.setItems([
            TestTextItem(id: "same", text: "same"),
            TestTextItem(id: "changed", text: "longer text"),
        ])
        #expect(controller.measuredItemSizes == ["same": CGSize(width: 600, height: 10)])
    }

    @Test func setItemsFastPathsMatchFullReplacementSemantics() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        let initial = [
            TestTextItem(id: "a", text: "v1"),
            TestTextItem(id: "b", text: "v1"),
        ]
        controller.setItems(initial)
        // Versions are never reused: unchanged content keeps its version, anything else gets a new one.
        var seen = Set(controller.itemVersions)
        let v0 = controller.itemVersions
        let key = LayoutKey(
            contentVersion: 0, width: 600, themeVersion: controller.appearance.themeVersion)
        controller.storePreparedItem(
            PreparedEntry(itemID: "a", key: key, content: EmptyPreparedItem(width: 600, height: 10)))
        controller.measuredItemSizes = [
            "a": CGSize(width: 600, height: 10),
            "b": CGSize(width: 600, height: 20),
        ]

        // Same IDs/order, partial content change.
        controller.setItems([
            TestTextItem(id: "a", text: "v1"),
            TestTextItem(id: "b", text: "v2"),
        ])
        #expect(controller.measuredItemSizes == ["a": CGSize(width: 600, height: 10)])
        #expect(controller.preparedCache.entries.keys.sorted() == ["a"])
        let v1 = controller.itemVersions
        #expect(v1[0] == v0[0] && v1[1] != v0[1] && !seen.contains(v1[1]))
        seen.formUnion(v1)

        // Same IDs/order, every item changes content.
        controller.measuredItemSizes = [
            "a": CGSize(width: 600, height: 10),
            "b": CGSize(width: 600, height: 25),
        ]
        controller.setItems([
            TestTextItem(id: "a", text: "v2"),
            TestTextItem(id: "b", text: "v3"),
        ])
        #expect(controller.measuredItemSizes.isEmpty)
        #expect(controller.preparedCache.entries.keys.sorted() == ["a"])
        let v2 = controller.itemVersions
        #expect(!seen.contains(v2[0]) && !seen.contains(v2[1]) && v2[0] != v2[1])
        seen.formUnion(v2)

        // Appending/prepending keeps all old items (matchedPrefix == items.count) and preserves
        // heights of unchanged items while forgetting changed ones.
        controller.measuredItemSizes = [
            "a": CGSize(width: 600, height: 10),
            "b": CGSize(width: 600, height: 25),
        ]
        controller.setItems([
            TestTextItem(id: "pre", text: "p"),
            TestTextItem(id: "a", text: "v2"),
            TestTextItem(id: "b", text: "v4"),
            TestTextItem(id: "post", text: "q"),
        ])
        #expect(controller.measuredItemSizes == ["a": CGSize(width: 600, height: 10)])
        #expect(controller.preparedCache.entries.keys.sorted() == ["a"])
        let v3 = controller.itemVersions
        #expect(v3[1] == v2[0])
        #expect(Set([v3[0], v3[2], v3[3]]).count == 3 && seen.isDisjoint(with: [v3[0], v3[2], v3[3]]))
        seen.formUnion(v3)

        // Full ID replacement (e.g. switching lists) drops old prepared entries and old heights
        // while preserving any height pre-populated for an incoming item.
        controller.measuredItemSizes = [
            "a": CGSize(width: 600, height: 10),
            "b": CGSize(width: 600, height: 25),
            "c": CGSize(width: 600, height: 40),
        ]
        controller.setItems([
            TestTextItem(id: "c", text: "new1"),
            TestTextItem(id: "d", text: "new2"),
        ])
        #expect(controller.measuredItemSizes == ["c": CGSize(width: 600, height: 40)])
        #expect(controller.preparedCache.isEmpty)
        #expect(controller.preparedCache.bytes == 0)
        let v4 = controller.itemVersions
        #expect(v4[0] != v4[1] && seen.isDisjoint(with: v4))

        // Clearing to empty drops everything.
        controller.setItems([])
        #expect(controller.measuredItemSizes.isEmpty)
        #expect(controller.preparedCache.isEmpty)
    }

    @Test func topAnchoredFeedStartsAtTopAndNeverPinsToEnd() {
        let config = DisplayConfiguration(
            laysOutItems: false,
            scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false))
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 640, height: 300)))
        let items = (0..<15).map { TestTextItem(id: "f\($0)", text: "Post \($0)") }
        controller.setItems(
            items,
            measuredSizes: Dictionary(
                uniqueKeysWithValues: items.map { ($0.id, CGSize(width: 640, height: 60)) }))
        controller.attach(host)

        #expect(host.isContentVisible)
        #expect(host.viewportTop == 0)
        #expect(!controller.isFollowing)

        // Appending more items at the tail must keep viewport at top (0).
        let more = (15..<20).map { TestTextItem(id: "f\($0)", text: "Post \($0)") }
        controller.replaceItems(
            15..<15, with: more,
            sizes: Dictionary(
                uniqueKeysWithValues: more.map { ($0.id, CGSize(width: 640, height: 60)) })
        )
        #expect(host.viewportTop == 0)
    }

    @Test func savedPlaceAndMeasuredSizesRoundTrip() throws {
        let config = DisplayConfiguration(
            layout: ListLayout(maxWidth: 760, horizontalPadding: 16),
            laysOutItems: false,
            scrollBehavior: .bottomPinned)
        let first = DisplayController(configuration: config)
        let host1 = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 640, height: 300)))
        let items = (0..<20).map { TestTextItem(id: "r\($0)", text: "Row \($0)") }
        let sizes = Dictionary(
            uniqueKeysWithValues: items.map { ($0.id, CGSize(width: 608, height: 50)) })
        first.setItems(items, measuredSizes: sizes)
        first.attach(host1)
        first.seedMeasuredSizes(
            DisplayMeasuredSizes(
                width: first.itemWidth, themeVersion: first.appearance.themeVersion, itemSizes: sizes,
                groupSizes: [:]))
        host1.simulateReaderScroll(to: 275, controller: first)

        let saved = try #require(first.savedPlace())
        let snapshot = try #require(first.snapshotMeasuredSizes())
        #expect(saved.anchorID == "r5")
        #expect(saved.offsetIntoItem == 25)
        #expect(snapshot.itemSizes["r5"]?.height == 50)

        let second = DisplayController(configuration: config)
        let host2 = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 640, height: 300)))
        second.restoreSavedPlace(saved)
        second.seedMeasuredSizes(snapshot)
        second.setItems(items)
        second.attach(host2)
        #expect(host2.viewportTop == 275)
        #expect(!second.isFollowing)
    }

    @Test func expandableItemExpandsAndRemapsSelection() async throws {
        let config = DisplayConfiguration(
            laysOutItems: true,
            scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false))
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 400)))
        let pending = LazyPlaceholderItem(
            id: "msg1#pending", groupID: "msg1", selectionGroupID: "msg1",
            sourceText: "Alpha\nBeta", expandedParts: ["Alpha", "Beta"], estimated: 80)
        controller.setItems([pending])
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "msg1#pending", offset: 0),
                focus: TextPosition(itemID: "msg1#pending", offset: 10)))
        #expect(controller.selectedText() == "Alpha\nBeta")

        controller.attach(host)
        for _ in 0..<60 where controller.items.count < 2 {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(controller.items.map(\.id) == ["msg1#0", "msg1#1"])
        #expect(controller.selectedText() == "Alpha\nBeta")
        #expect(controller.selection?.anchor == TextPosition(itemID: "msg1#0", offset: 0))
        #expect(controller.selection?.focus == TextPosition(itemID: "msg1#1", offset: 4))
    }

    @Test func selectionAcrossItemsAndGroupSelection() throws {
        let config = DisplayConfiguration(
            laysOutItems: true,
            scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false))
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 400)))
        let items: [any DisplayItem] = [
            TestTextItem(id: "a", text: "First message line one", selectionGroupID: "g1"),
            TestTextItem(id: "b", text: "First message line two", selectionGroupID: "g1"),
            TestTextItem(id: "c", text: "Second message", selectionGroupID: "g2"),
        ]
        controller.setItems(items)
        controller.attach(host)
        controller.ensureVisibleItemsReady(in: CGRect(x: 0, y: 0, width: 500, height: 400))

        controller.selectAll()
        #expect(
            controller.selectedText()
                == "First message line one\nFirst message line two\nSecond message")

        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "a", offset: 0),
                focus: TextPosition(itemID: "a", offset: 5)))
        controller.selectCurrentGroup()
        #expect(controller.selectedText() == "First message line one\nFirst message line two")

        let ctx = try #require(controller.selectionContext())
        #expect(ctx.selectionGroupIDs == ["g1"])
        #expect(ctx.itemIDs == ["a", "b"])
    }

    @Test func removingSelectedItemsClearsStaleSelectionAndResumesBackfill() {
        let config = DisplayConfiguration(
            laysOutItems: false,
            scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false))
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 400)))
        controller.setItems([
            TestTextItem(id: "a", text: "Hello"), TestTextItem(id: "b", text: "World"),
        ])
        controller.attach(host)
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "a", offset: 0),
                focus: TextPosition(itemID: "a", offset: 5)))
        #expect(controller.shouldPauseBackfill)

        controller.replaceItems(0..<1, with: [])
        #expect(controller.selection == nil)
        #expect(!controller.shouldPauseBackfill)
    }

    @Test func leadingEdgeProximityFiresOncePerEntry() {
        let config = DisplayConfiguration(
            laysOutItems: false,
            scrollBehavior: ScrollBehavior(anchorEdge: .bottom, pinsToEnd: true))
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 300)))
        var leadingHits = 0
        controller.onNearLeadingEdge = { leadingHits += 1 }
        let items = (0..<40).map { TestTextItem(id: "x\($0)", text: "Item \($0)") }
        controller.setItems(
            items,
            measuredSizes: Dictionary(
                uniqueKeysWithValues: items.map { ($0.id, CGSize(width: 600, height: 50)) }))
        controller.attach(host)

        #expect(leadingHits == 0)

        host.simulateReaderScroll(to: 100, controller: controller)
        #expect(leadingHits == 1)
        host.simulateReaderScroll(to: 80, controller: controller)
        #expect(leadingHits == 1)
        host.simulateReaderScroll(to: 900, controller: controller)
        host.simulateReaderScroll(to: 50, controller: controller)
        #expect(leadingHits == 2)
    }

    @Test func selectingTextStopsBottomFollowingUntilReaderReturnsToEnd() {
        let config = DisplayConfiguration(
            layout: ListLayout(maxWidth: 760, horizontalPadding: 16),
            laysOutItems: false,
            scrollBehavior: .bottomPinned)
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 640, height: 300)))
        let initial = (0..<20).map { TestTextItem(id: "m\($0)", text: "Message \($0)") }
        controller.setItems(
            initial,
            measuredSizes: Dictionary(
                uniqueKeysWithValues: initial.map { ($0.id, CGSize(width: 608, height: 50)) }))
        controller.attach(host)

        #expect(controller.isFollowing)
        #expect(host.viewportTop == 700)

        // Selecting text stops bottom following so streaming growth below does not move the viewport.
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "m18", offset: 0),
                focus: TextPosition(itemID: "m18", offset: 7)))
        #expect(!controller.isFollowing)

        // Growing the last item simulates incoming streamed lines.
        controller.setSizes(["m19": CGSize(width: 608, height: 250)])
        #expect(host.viewportTop == 700)
        #expect(!controller.isEndVisible)

        // Clearing selection keeps the reader where they were; scrolling to the end resumes following.
        controller.setSelection(nil)
        #expect(!controller.isFollowing)
        #expect(host.viewportTop == 700)
        host.simulateReaderScroll(to: 900, controller: controller)
        #expect(controller.isFollowing)
    }

    /// VoiceOver moves to the next listed element, which scrolls it into view. However tall the
    /// items, the list around the view includes the next and the previous item, so moving on from
    /// each element reaches every item in turn.
    @Test func voiceOverListsTheItemsPastTallOnes() {
        let config = DisplayConfiguration(
            layout: ListLayout(maxWidth: 640, horizontalPadding: 16), laysOutItems: false)
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 640, height: 300)))
        let messages = (0..<6).map { TestTextItem(id: "m\($0)", text: "Message \($0)") }
        controller.setItems(
            messages,
            measuredSizes: Dictionary(
                uniqueKeysWithValues: messages.map { ($0.id, CGSize(width: 608, height: 1_000)) }))
        controller.attach(host)
        var reached = ["m0"]
        var visible = CGRect(x: 0, y: 0, width: 640, height: 300)
        while let last = reached.last, reached.count < messages.count {
            let listed = controller.accessibleItems(around: visible)
            guard let i = listed.firstIndex(where: { $0.id == last }), i + 1 < listed.count else { break }
            // Scrolling the next element into view shows its top.
            reached.append(listed[i + 1].id)
            visible.origin.y = listed[i + 1].frame.minY
        }
        #expect(reached == messages.map(\.id))
        let atEnd = controller.accessibleItems(around: visible)
        #expect(atEnd.map(\.id) == ["m3", "m4", "m5"])
    }

    /// A drag past the bottom edge autoscrolls to the end, which resumes following; the drag's
    /// later steps extend the selection and must not pause it again, or the view chases the end in
    /// steps and the end's visibility (a jump-to-bottom button) flips every few frames.
    @Test func extendingASelectionKeepsFollowingResumedAtTheEnd() {
        let config = DisplayConfiguration(
            layout: ListLayout(maxWidth: 640, horizontalPadding: 16), laysOutItems: false,
            scrollBehavior: .bottomPinned)
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 640, height: 300)))
        let initial = (0..<20).map { TestTextItem(id: "m\($0)", text: "Message \($0)") }
        controller.setItems(
            initial,
            measuredSizes: Dictionary(
                uniqueKeysWithValues: initial.map { ($0.id, CGSize(width: 608, height: 50)) }))
        controller.attach(host)
        let anchor = TextPosition(itemID: "m18", offset: 0)

        controller.setSelection(
            DisplaySelection(anchor: anchor, focus: TextPosition(itemID: "m18", offset: 7)))
        #expect(!controller.isFollowing)
        controller.setSizes(["m19": CGSize(width: 608, height: 250)])
        host.simulateReaderScroll(to: 900, controller: controller)
        #expect(controller.isFollowing)

        controller.setSelection(
            DisplaySelection(anchor: anchor, focus: TextPosition(itemID: "m19", offset: 3)))
        #expect(controller.isFollowing)
        controller.setSizes(["m19": CGSize(width: 608, height: 300)])
        #expect(host.viewportTop == 950)
        #expect(controller.isEndVisible)

        // A new selection elsewhere still pauses following.
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "m17", offset: 0),
                focus: TextPosition(itemID: "m17", offset: 3)))
        #expect(!controller.isFollowing)
    }

    private func waterfall(_ heights: [CGFloat]) -> (
        DisplayController, FakeDisplayHost, [any DisplayItem], [String: CGSize]
    ) {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: WaterfallLayout(
                    columns: .fixed(2), columnSpacing: 12, rowSpacing: 12, insets: DisplayEdgeInsets(all: 12)),
                laysOutItems: false, scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 400)))
        let items: [any DisplayItem] = heights.indices.map { TestTextItem(id: "c\($0)", text: "card \($0)") }
        let sizes = Dictionary(
            uniqueKeysWithValues: heights.enumerated().map { ("c\($0)", CGSize(width: 232, height: $1)) })
        controller.setItems(items, measuredSizes: sizes)
        controller.attach(host)
        return (controller, host, items, sizes)
    }

    /// A browser anchors on the first item at least partly visible and keeps its distance from
    /// the viewport top, so a change elsewhere never moves what the reader sees.
    @Test func multiColumnViewportStaysPutThroughChangesElsewhere() {
        // The top sits in the leading column's gap after c0 (12..<200, c2 from 212), nearer c0.
        let (gap, gapHost, _, _) = waterfall((0..<40).map { $0.isMultiple(of: 2) ? 188 : 288 })
        gapHost.simulateReaderScroll(to: 205, controller: gap)
        gap.setSizes(["c39": CGSize(width: 232, height: 300)])
        #expect(gapHost.viewportTop == 205)

        // The leading column ends at 561, above the top; the trailing column's c10 runs on.
        let (column, host, items, sizes) = waterfall([101, 100, 100, 100, 100, 100, 100, 100, 100, 100, 2_000])
        #expect(column.layout.frame(forItemAt: 9).maxY == 561)
        host.simulateReaderScroll(to: 800, controller: column)
        let saved = column.savedPlace()
        column.setSizes(["c3": CGSize(width: 232, height: 101)])
        #expect(host.viewportTop == 800)

        let (restored, restoredHost, _, _) = waterfall([])
        restored.detach(restoredHost)
        restored.setItems(items, measuredSizes: sizes)
        if let saved { restored.restoreSavedPlace(saved) }
        restored.attach(restoredHost)
        #expect(restoredHost.viewportTop == 800)
    }

    @Test func splittingTheItemUnderTheViewportKeepsItsText() {
        let config = DisplayConfiguration(
            laysOutItems: false, scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false))
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 400)))
        var items: [any DisplayItem] = [TestTextItem(id: "a", text: "Alpha\nBeta", groupID: "m")]
        var sizes = ["a": CGSize(width: 500, height: 200)]
        for i in 0..<10 {
            items.append(TestTextItem(id: "n\(i)", text: "next"))
            sizes["n\(i)"] = CGSize(width: 500, height: 100)
        }
        controller.setItems(items, measuredSizes: sizes)
        controller.attach(host)
        host.simulateReaderScroll(to: 100, controller: controller)
        // Streaming splits the item 100 pt into which the viewport starts, at the same total height.
        controller.replaceItems(
            0..<1,
            with: [
                TestTextItem(id: "a", text: "Alpha", groupID: "m"), TestTextItem(id: "b", text: "Beta", groupID: "m"),
            ],
            sizes: ["a": CGSize(width: 500, height: 60), "b": CGSize(width: 500, height: 140)])
        #expect(host.viewportTop == 100)
    }

    /// While the window is resized every width step would leave offscreen work stale, so it waits
    /// and then runs once, at the final width.
    @Test func offscreenWorkWaitsForALiveResizeToEnd() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 400)))
        let long = String(repeating: "Lorem ipsum dolor sit amet, consectetur adipiscing elit. ", count: 12)
        var items: [any DisplayItem] = (0..<5).map { TestTextItem(id: "t\($0)", text: "Visible \($0)") }
        items.append(GatedItem(id: "spacer", height: 1150))
        for i in 0..<10 {
            items.append(
                LazyPlaceholderItem(
                    id: "p\(i)", groupID: "g\(i)", sourceText: "source", expandedParts: [long, long], estimated: 30))
        }
        func placeholders() -> Int { controller.items.count { $0 is LazyPlaceholderItem } }
        controller.setItems(items)
        host.inLiveResize = true
        controller.attach(host)
        host.viewport = DisplayViewport(size: CGSize(width: 420, height: 400))
        controller.viewportDidChange()
        let showDeadline = ContinuousClock.now + .seconds(60)
        while !host.isContentVisible, ContinuousClock.now < showDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(host.isContentVisible)
        #expect(placeholders() == 10)

        host.inLiveResize = false
        controller.liveResizeDidEnd()
        let deadline = ContinuousClock.now + .seconds(60)
        while placeholders() > 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(placeholders() == 0)
    }

    @Test func selectionOffsetsAreClampedToTheText() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setItems([TestTextItem(id: "a", text: "One"), TestTextItem(id: "b", text: "Two")])
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "a", offset: -2), focus: TextPosition(itemID: "b", offset: 9)))
        #expect(
            controller.selection
                == DisplaySelection(
                    anchor: TextPosition(itemID: "a", offset: 0), focus: TextPosition(itemID: "b", offset: 3)))
    }

    @Test func widthChangeOnFrameTickingHostYieldsAndRebuildsOnceAfterQuietFrames() async throws {
        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 400)))
        host.deliversFrameTicks = true
        let initial: [any DisplayItem] = (0..<5).map { TestTextItem(id: "t\($0)", text: "Row \($0)") }
        controller.setItems(initial)
        controller.attach(host)
        let deadline = ContinuousClock.now + .seconds(60)
        while !host.isContentVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.isContentVisible)

        let placeholders: [any DisplayItem] =
            [GatedItem(id: "spacer", height: 1150)]
            + (0..<10).map { i in
                LazyPlaceholderItem(
                    id: "p\(i)", groupID: "g\(i)", sourceText: "src",
                    expandedParts: [String(repeating: "word ", count: 10)], estimated: 30)
            }
        controller.replaceItems(controller.items.count..<controller.items.count, with: placeholders)

        // Programmatic width change (not OS live resize) marks isResizing and yields backfill.
        host.viewport = DisplayViewport(size: CGSize(width: 480, height: 400))
        controller.viewportDidChange()
        #expect(controller.isResizing)
        #expect(controller.shouldPauseBackfill)
        #expect(host.needsFrameUpdates)
        let genAfterFirstStep = controller.backfillGeneration

        // Subsequent width steps each frame keep backfill paused without rebuilding jobs.
        for width in [460, 440, 420] {
            controller.frameDidTick()
            host.viewport = DisplayViewport(size: CGSize(width: CGFloat(width), height: 400))
            controller.viewportDidChange()
            #expect(controller.isResizing)
            #expect(controller.backfillGeneration == genAfterFirstStep)
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(controller.items.count { $0 is LazyPlaceholderItem } == 10)

        // Quiet display frames end resize mode, stop frame updates, and rebuild backfill once.
        let placementsBefore = host.placementRequests
        for _ in 0..<(DisplayController.quietFramesToResume - 1) {
            controller.frameDidTick()
            #expect(controller.isResizing)
        }
        controller.frameDidTick()
        #expect(!controller.isResizing)
        #expect(!controller.shouldPauseBackfill)
        #expect(!host.needsFrameUpdates)
        #expect(controller.backfillGeneration == genAfterFirstStep + 1)
        #expect(host.placementRequests > placementsBefore)

        let resumeDeadline = ContinuousClock.now + .seconds(60)
        while controller.items.count(where: { $0 is LazyPlaceholderItem }) > 0,
            ContinuousClock.now < resumeDeadline
        {
            if controller.hasPendingInboxDrain { controller.frameDidTick() }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.items.count { $0 is LazyPlaceholderItem } == 0)
    }

    @Test func liveScrollAndLiveResizeHoldOffscreenWorkAcrossQuietFrames() async throws {
        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 400)))
        host.deliversFrameTicks = true
        controller.setItems((0..<10).map { TestTextItem(id: "r\($0)", text: "Row \($0)") })
        controller.attach(host)
        let deadline = ContinuousClock.now + .seconds(60)
        while !host.isContentVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!controller.isAwaitingInitialAlignment)

        host.isLiveScrolling = true
        host.simulateReaderScroll(to: 20, controller: controller)
        for _ in 0..<4 { controller.frameDidTick() }
        #expect(controller.shouldPauseBackfill)
        #expect(host.needsFrameUpdates)

        host.isLiveScrolling = false
        for _ in 0..<DisplayController.quietFramesToResume { controller.frameDidTick() }
        #expect(!controller.shouldPauseBackfill && !controller.queue.isBackfillPaused)
        #expect(!host.needsFrameUpdates)

        // Live resize stays held even if liveResizeDidEnd() is never called (e.g. missed KVO),
        // and recovers as soon as host.inLiveResize reads false across quiet display frames.
        host.inLiveResize = true
        host.viewport = DisplayViewport(size: CGSize(width: 500, height: 400))
        controller.viewportDidChange()
        for _ in 0..<(DisplayController.quietFramesToResume + 2) { controller.frameDidTick() }
        #expect(controller.isResizing)
        #expect(controller.shouldPauseBackfill)

        host.inLiveResize = false
        for _ in 0..<DisplayController.quietFramesToResume { controller.frameDidTick() }
        #expect(!controller.isResizing)
        #expect(!controller.shouldPauseBackfill)
    }

    /// A touch that rests and lifts never reports its end, also when there is no offscreen work to resume.
    @Test func framesStopAfterAnUnreportedGesture() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 400)))
        host.deliversFrameTicks = true
        controller.setItems([TestTextItem(id: "a", text: "words")])
        controller.attach(host)
        controller.storePreparedItem(controller.prepareRequest(forItemAt: 0).prepare())
        for _ in 0...DisplayController.quietFramesToResume { controller.frameDidTick() }
        host.isLiveScrolling = true
        controller.updateFrameUpdates()
        controller.frameDidTick()
        #expect(host.needsFrameUpdates)
        host.isLiveScrolling = false
        for _ in 0...DisplayController.quietFramesToResume { controller.frameDidTick() }
        #expect(!host.needsFrameUpdates)
    }

    @Test func seededSizesApplyWhenTheirThemeArrives() async throws {
        let (controller, host) = try await frameTickingController(rows: 200)
        defer { controller.detach(host) }
        let last = CGSize(width: controller.itemWidth, height: 123)
        controller.seedMeasuredSizes(
            DisplayMeasuredSizes(width: controller.itemWidth, themeVersion: 9, itemSizes: ["r199": last]))
        #expect(controller.layout.size(at: 199) != last)
        controller.setTheme(nil, version: 9)
        #expect(controller.layout.size(at: 199) == last)
    }

    /// UIKit's bands cover the selected characters and no others, also where the first or last line
    /// mixes directions and one band from the caret would cover the wrong half.
    @Test(arguments: [
        "one مرحبا two three", "مرحبا one two إلى three", "abc שלום 123 עולם def", "plain words only", "كلمات عربية فقط هنا",
    ])
    func selectionBandsCoverOnlySelectedCharacters(text: String) {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(500)
        controller.setItems([TextItem(id: "a", text: text + "\n" + text), TextItem(id: "b", text: text)])
        for index in 0..<2 { controller.storePreparedItem(controller.prepareRequest(forItemAt: index).prepare()) }
        let length = text.utf16.count
        let places = (0...(2 * length + 1)).map { TextPosition(itemID: "a", offset: $0) }
            + (0...length).map { TextPosition(itemID: "b", offset: $0) }
        let characters = places.compactMap { place -> (order: Int, middle: CGPoint)? in
            guard let next = controller.position(from: place, offset: 1), next.itemID == place.itemID,
                controller.text(from: place, to: next) != "\n",
                let rect = controller.selectionRects(from: place, to: next).first, rect.width > 3
            else { return nil }
            return (places.firstIndex(of: place) ?? 0, CGPoint(x: rect.midX, y: rect.midY))
        }
        #expect(characters.count > 2 * length)
        for start in stride(from: 0, to: places.count, by: 3) {
            for end in stride(from: start + 1, to: places.count, by: 2) {
                let bands = controller.columnSelectionRects(from: places[start], to: places[end])
                let wrong = characters.filter { character in
                    bands.contains { $0.rect.contains(character.middle) } != (start..<end).contains(character.order)
                }
                #expect(wrong.isEmpty, "\(start)..<\(end): \(wrong) in \(bands)")
                #expect(bands.filter(\.isStart).count == 1)
                #expect(bands.filter(\.isEnd).count == 1)
                // Bands stay in the column, and those of a selection that goes on to another line reach its edge.
                let column = controller.layout.frame(forItemAt: 0)
                #expect(bands.allSatisfy { $0.rect.minX >= column.minX && $0.rect.maxX <= column.maxX })
                guard let from = controller.caretRect(for: places[start]), let to = controller.caretRect(for: places[end]),
                    from.minY < to.minY
                else { continue }
                let isRTL = (controller.preparedEntry(forItemID: places[start].itemID)?.content as? any SelectablePreparedItem)?.isRightToLeft(at: places[start].offset) == true
                let (first, last) = (bands.filter { $0.rect.minY == from.minY }, bands.filter { $0.rect.minY == to.minY })
                #expect(first.contains { isRTL ? $0.rect.minX == column.minX : $0.rect.maxX == column.maxX })
                #expect(to.minX == column.minX || last.contains { isRTL ? $0.rect.maxX == column.maxX : $0.rect.minX == column.minX })
            }
        }
    }

    /// The highlight of mixed text in a later column is worked out from that column's own offsets.
    @Test func selectionBandsInsideALaterColumnCoverOnlySelectedCharacters() throws {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(600)
        controller.setItems([ColumnsTestItem(id: "a", columns: ["plain cell", "one مرحبا two\nnext"], hasHitRects: false)])
        controller.storePreparedItem(controller.prepareRequest(forItemAt: 0).prepare())
        func place(_ offset: Int) -> TextPosition { TextPosition(itemID: "a", offset: 11 + offset) }
        func middle(_ offset: Int) throws -> CGPoint {
            let rect = try #require(controller.selectionRects(from: place(offset), to: place(offset + 1)).first)
            return CGPoint(x: rect.midX, y: rect.midY)
        }
        let bands = controller.columnSelectionRects(from: place(0), to: place(6))
        for offset in [0, 1, 4, 5, 6, 7, 8, 10, 11] {
            let middle = try middle(offset)
            #expect(bands.contains { $0.rect.contains(middle) } == (offset < 6), "\(offset) in \(bands)")
        }
    }

    @Test func verticalMovesCountAnEmptyItemAsOneLine() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(500)
        controller.setItems(["one", "", "two", "three"].enumerated().map { TextItem(id: "i\($0.offset)", text: $0.element) })
        for index in 0..<4 { controller.storePreparedItem(controller.prepareRequest(forItemAt: index).prepare()) }
        for from in 0..<4 {
            for to in 0..<4 where from != to {
                let start = TextPosition(itemID: "i\(from)", offset: 0)
                #expect(controller.positionVertically(from: start, lineOffset: to - from)?.itemID == "i\(to)")
            }
        }
    }

    /// Text an item can copy but doesn't draw as lines, such as a formula's, is highlighted whole.
    @Test func selectionBandsCoverAnItemWhoseTextHasNoLines() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(500)
        controller.setItems([TextItem(id: "a", text: "words"), LinelessItem(id: "b")])
        for index in 0..<2 { controller.storePreparedItem(controller.prepareRequest(forItemAt: index).prepare()) }
        let bands = controller.columnSelectionRects(
            from: TextPosition(itemID: "a", offset: 0), to: TextPosition(itemID: "b", offset: 5))
        #expect(bands.contains { $0.rect.contains(controller.layout.frame(forItemAt: 1).insetBy(dx: 1, dy: 1)) })
    }

    /// A resting finger lifts without a callback. Whatever runs before the next frame sees, the work
    /// it held back has to resume.
    @Test func workHeldByASilentTouchResumesAfterAnyUpdate() async throws {
        let (controller, host) = try await frameTickingController(rows: 60)
        try await runFrames(controller, host) { controller.backfill == .idle && !host.needsFrameUpdates }
        host.isLiveScrolling = true
        controller.setTheme(nil, version: 7)
        try await runFrames(controller, host) { controller.preparedEntry(forItemAt: 0)?.key == controller.currentKey(forItemAt: 0) }
        #expect(controller.queue.isBackfillPaused && host.needsFrameUpdates)

        host.isLiveScrolling = false
        controller.updating {}
        try await runFrames(controller, host) { controller.backfill == .idle && !host.needsFrameUpdates }
        #expect(controller.backfill == .idle && !controller.queue.isBackfillPaused && !host.needsFrameUpdates)
    }

    private func frameTickingController(rows: Int, ticks: Bool = true) async throws -> (
        DisplayController, FakeDisplayHost
    ) {
        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 400)))
        host.deliversFrameTicks = ticks
        controller.setItems((0..<rows).map { TestTextItem(id: "r\($0)", text: "Row \($0)") })
        controller.attach(host)
        let deadline = ContinuousClock.now + .seconds(60)
        while !host.isContentVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.isContentVisible)
        return (controller, host)
    }

    /// Ticks like a display link: only while the controller asks for frames.
    private func runFrames(
        _ controller: DisplayController, _ host: FakeDisplayHost, until done: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !done(), ContinuousClock.now < deadline {
            if host.needsFrameUpdates { controller.frameDidTick() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Waits without ticking, as while the view keeps changing.
    private func waitWithoutFrames(until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !done(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func placeholders(_ count: Int, estimated: CGFloat = 30) -> [any DisplayItem] {
        (0..<count).map { i in
            LazyPlaceholderItem(
                id: "p\(i)", groupID: "g\(i)", sourceText: "src",
                expandedParts: [String(repeating: "word ", count: 10)], estimated: estimated)
        }
    }

    /// A streamed reply pauses offscreen work every chunk; a job finishing after a pause keeps its
    /// result rather than running again.
    @Test func offscreenWorkFinishingDuringAPauseIsKept() async throws {
        let (controller, host) = try await frameTickingController(rows: 5)
        let gate = Gate()
        // The spacer puts "slow" past the urgent work window (1200 pt) but inside keptBand (1600 pt).
        controller.replaceItems(
            5..<5,
            with: [
                GatedItem(id: "spacer", height: 1200),
                GatedItem(id: "slow", height: 50, gate: gate),
            ])
        try await runFrames(controller, host) { gate.runs == 1 }
        #expect(gate.runs == 1)

        controller.scrollableRegionDidScroll(itemID: "r0", scrollX: 10)
        #expect(controller.shouldPauseBackfill)
        let placements = host.placementRequests
        gate.open()
        try await waitWithoutFrames { !controller.deferredBackfillResults.isEmpty }
        #expect(controller.deferredBackfillResults.count == 1)
        #expect(host.placementRequests == placements)

        try await runFrames(controller, host) { controller.measuredItemSizes["slow"] != nil }
        #expect(controller.measuredItemSizes["slow"] != nil)
        #expect(gate.runs == 1)
    }

    // An iOS touch that never drags reads as live scrolling (`isTracking`) but ends with no
    // callback, and custom hosts may not report a gesture's end. Work it held resumes next frame.

    @Test func aTapThatClearsTheSelectionDoesNotStrandOffscreenWork() async throws {
        let (controller, host) = try await frameTickingController(rows: 5)
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "r0", offset: 0),
                focus: TextPosition(itemID: "r1", offset: 2))
        )
        controller.replaceItems(
            5..<5, with: [GatedItem(id: "spacer", height: 1200)] + placeholders(8))
        try await runFrames(controller, host) { !host.needsFrameUpdates }
        #expect(controller.items.count { $0 is LazyPlaceholderItem } == 8)

        host.isLiveScrolling = true
        controller.setSelection(nil)
        host.isLiveScrolling = false
        try await runFrames(controller, host) {
            !controller.items.contains { $0 is LazyPlaceholderItem }
        }
        #expect(!controller.items.contains { $0 is LazyPlaceholderItem })
    }

    @Test func aThemeChangeDuringATouchDoesNotStrandOffscreenWork() async throws {
        let (controller, host) = try await frameTickingController(rows: 5)
        let far = Gate(isOpen: true)
        controller.replaceItems(
            5..<5,
            with: [
                GatedItem(id: "spacer", height: 1200), GatedItem(id: "far", height: 50, gate: far),
            ])
        try await runFrames(controller, host) { far.runs == 1 && !host.needsFrameUpdates }
        #expect(far.runs == 1)

        host.isLiveScrolling = true
        controller.setTheme(nil, version: controller.appearance.themeVersion + 1)
        host.isLiveScrolling = false
        try await runFrames(controller, host) { controller.measuredItemSizes["far"] != nil }
        #expect(controller.measuredItemSizes["far"] != nil)
        #expect(far.runs == 2)
    }

    @Test func workFinishingDuringATouchDoesNotStrandOffscreenWork() async throws {
        let (controller, host) = try await frameTickingController(rows: 5)
        let gate = Gate()
        controller.replaceItems(
            5..<5,
            with: [
                GatedItem(id: "spacer", height: 1200),
                GatedItem(id: "slow", height: 50, gate: gate),
                GatedItem(id: "next", height: 50),
            ])
        try await runFrames(controller, host) { gate.runs == 1 }
        #expect(gate.runs == 1)

        host.isLiveScrolling = true
        gate.open()
        try await waitWithoutFrames { !controller.deferredBackfillResults.isEmpty }
        host.isLiveScrolling = false
        try await runFrames(controller, host) {
            controller.measuredItemSizes["slow"] != nil
                && controller.measuredItemSizes["next"] != nil
        }
        #expect(controller.measuredItemSizes["slow"] != nil)
        #expect(controller.measuredItemSizes["next"] != nil)
    }

    @Test(arguments: [true, false])
    func itemsAddedDuringBackfillAreMeasured(ticks: Bool) async throws {
        let (controller, host) = try await frameTickingController(rows: 5, ticks: ticks)
        let gate = Gate()
        controller.replaceItems(
            5..<5,
            with: [
                GatedItem(id: "spacer", height: 1200),
                GatedItem(id: "slow", height: 50, gate: gate),
            ])
        try await runFrames(controller, host) { gate.runs == 1 }
        #expect(controller.backfill == .running)

        controller.replaceItems(7..<7, with: [GatedItem(id: "late", height: 50)])
        gate.open()
        let measured = { controller.measuredItemSizes["late"] != nil }
        if ticks {
            try await runFrames(controller, host, until: measured)
        } else {
            try await waitWithoutFrames(until: measured)
        }
        #expect(measured())
    }

    @Test(arguments: ["update", "update with NaN size", "update to sized placeholder", "set"])
    func anOffscreenItemThatChangesIsPreparedAgain(entryPoint: String) async throws {
        let (controller, host) = try await frameTickingController(rows: 5)
        controller.replaceItems(
            5..<5, with: [GatedItem(id: "spacer", height: 1200), GatedItem(id: "far", height: 50)])
        try await runFrames(controller, host) {
            controller.measuredItemSizes["far"] != nil && controller.backfill == .idle
                && !host.needsFrameUpdates
        }
        #expect(controller.backfill == .idle)

        let taller = GatedItem(id: "far", height: 90)
        let size = CGSize(width: 600, height: 400)
        switch entryPoint {
        case "update": controller.updateItems([(index: 6, item: taller)])
        case "update with NaN size":
            let unknown = CGSize(width: 600, height: CGFloat.nan)
            controller.updateItems([(index: 6, item: taller)], sizes: ["far": unknown])
        case "update to sized placeholder":
            let placeholder = LazyPlaceholderItem(
                id: "far", groupID: "far", sourceText: "src", expandedParts: ["x"], estimated: 400)
            controller.updateItems([(index: 6, item: placeholder)], sizes: ["far": size])
        default: controller.setItems(controller.items.dropLast() + [taller])
        }
        let done = {
            entryPoint == "update to sized placeholder"
                ? !controller.items.contains { $0 is LazyPlaceholderItem }
                : controller.measuredItemSizes["far"]?.height == 90
        }
        try await runFrames(controller, host, until: done)
        #expect(done())
    }

    /// Results are held through any selection, a caret included, so the queue pauses for the same.
    @Test func offscreenWorkPausesForAnySelection() async throws {
        let (controller, host) = try await frameTickingController(rows: 5)
        try await runFrames(controller, host) { !host.needsFrameUpdates }
        let caret = DisplaySelection(caret: TextPosition(itemID: "r0", offset: 1))
        let range = DisplaySelection(
            anchor: TextPosition(itemID: "r0", offset: 0),
            focus: TextPosition(itemID: "r1", offset: 2))

        controller.setSelection(caret)
        controller.setSelection(range)
        #expect(controller.queue.isBackfillPaused)
        controller.setSelection(nil)
        #expect(!controller.queue.isBackfillPaused)
        controller.setSelection(range)
        controller.setSelection(caret)
        #expect(controller.queue.isBackfillPaused == controller.shouldPauseBackfill)
    }

    /// Sizes measured this session or remembered from an earlier one describe the old content, so
    /// a change stops them from being used as the estimate or saved again.
    @Test(arguments: ["update", "update with a size", "replace", "set"])
    func aChangeForgetsSizesOfTheOldContent(entryPoint: String) {
        let controller = DisplayController()
        controller.setViewportWidth(600)
        let items = [TestTextItem(id: "a", text: "A"), TestTextItem(id: "b", text: "B")]
        controller.setItems(items)
        let size = CGSize(width: controller.itemWidth, height: 333)
        controller.seedMeasuredSizes(
            DisplayMeasuredSizes(
                width: controller.itemWidth, themeVersion: controller.appearance.themeVersion,
                itemSizes: ["a": size, "b": size], groupSizes: ["a": size, "b": size]))
        controller.storePreparedItem(
            PreparedEntry(
                itemID: "a", key: controller.currentKey(forItemAt: 0),
                content: EmptyPreparedItem(size: size)))

        let changed = TestTextItem(id: "a", text: "A, longer")
        switch entryPoint {
        case "update": controller.updateItems([(index: 0, item: changed)])
        case "update with a size":
            controller.updateItems([(index: 0, item: changed)], sizes: ["a": .zero])
        case "replace": controller.replaceItems(0..<1, with: [changed])
        default: controller.setItems([changed, items[1]])
        }
        let saved = controller.snapshotMeasuredSizes()
        #expect(saved?.itemSizes["a"] == nil)
        #expect(saved?.groupSizes["a"] == nil)
        #expect(saved?.itemSizes["b"] == size)
        if entryPoint == "replace" { #expect(controller.layout.size(at: 0) != size) }
    }

    @Test func aGroupIsSavedOnlyOnceAllItsItemsAreMeasured() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(600)
        controller.setItems(["a", "b", "c"].map { TestTextItem(id: $0, text: $0, groupID: $0 == "c" ? "other" : "pair") })
        func measure(_ index: Int, height: CGFloat) {
            controller.storePreparedItem(
                PreparedEntry(
                    itemID: controller.items[index].id, key: controller.currentKey(forItemAt: index),
                    content: EmptyPreparedItem(width: controller.itemWidth, height: height)))
        }
        measure(0, height: 30)
        measure(2, height: 50)
        #expect(controller.snapshotMeasuredSizes()?.groupSizes.mapValues(\.height) == ["other": 50])
        measure(1, height: 12)
        #expect(controller.snapshotMeasuredSizes()?.groupSizes.mapValues(\.height) == ["other": 50, "pair": 42])
    }

    /// Backfill expands placeholders inside `keptBand` (including items pulled in as placeholders
    /// shrink), skips far-offscreen placeholders while idle, and expands them when scrolled near.
    @Test func boundedBackfillExpandsKeptBandAndSkipsFarOffscreenUntilScrolled() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 400)))
        var items: [any DisplayItem] = (0..<5).map { TestTextItem(id: "t\($0)", text: "Visible \($0)") }
        // 8 shrinking placeholders inside/entering keptBand (estimated 250 -> ~20 pt expanded).
        for i in 0..<8 {
            items.append(
                LazyPlaceholderItem(
                    id: "near\(i)", groupID: "gnear\(i)", sourceText: "near \(i)",
                    expandedParts: ["Short \(i)"], estimated: 250))
        }
        // Far spacer + placeholder well past keptBand (4 * 400 = 1600 pt).
        items.append(GatedItem(id: "farSpacer", height: 6000))
        items.append(
            LazyPlaceholderItem(
                id: "far0", groupID: "gfar0", sourceText: "far 0",
                expandedParts: ["Far expanded"], estimated: 200))

        controller.setItems(items)
        controller.attach(host)
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            if host.isContentVisible, controller.backfill == .idle,
                !controller.items.contains(where: { $0.id.hasPrefix("near") && $0 is LazyPlaceholderItem })
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        // All near placeholders expanded (even those pulled into keptBand as earlier ones shrank).
        #expect(!controller.items.contains { $0.id.hasPrefix("near") && $0 is LazyPlaceholderItem })
        // Far placeholder remained unexpanded while sitting idle at the top.
        #expect(controller.items.contains { $0.id == "far0" && $0 is LazyPlaceholderItem })
        #expect(controller.backfill == .idle)

        // Scrolling near the far placeholder expands it cleanly.
        host.simulateReaderScroll(to: 5200, controller: controller)
        let scrollDeadline = ContinuousClock.now + .seconds(60)
        while controller.items.contains(where: { $0.id == "far0" && $0 is LazyPlaceholderItem }),
            ContinuousClock.now < scrollDeadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.items.contains { $0 is LazyPlaceholderItem })
    }

    @Test func frameTickingHostDrainsBatchesPerFrameWithoutPrematureBackfillRefill() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        host.deliversFrameTicks = true
        controller.setItems((0..<3).map { TestTextItem(id: "vis\($0)", text: "Visible \($0)") })
        controller.attach(host)
        let revealDeadline = ContinuousClock.now + .seconds(60)
        while !host.isContentVisible, ContinuousClock.now < revealDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Hold backfill paused while appending more than `maxExpandedItemsPerFrame` placeholders
        // inside keptBand (1200 pt), then verify draining across frame ticks converges cleanly.
        let total = DisplayController.maxExpandedItemsPerFrame + 16
        let placeholders: [any DisplayItem] = (0..<total).map { i in
            LazyPlaceholderItem(
                id: "p\(i)", groupID: "g\(i)", sourceText: "src \(i)", expandedParts: ["Row \(i)"], estimated: 20)
        }
        host.inLiveResize = true
        controller.replaceItems(3..<3, with: placeholders)
        host.inLiveResize = false
        controller.liveResizeDidEnd()

        let genAfterFirstBatch = controller.backfillGeneration
        let waveDeadline = ContinuousClock.now + .seconds(60)
        while controller.items.contains(where: { $0 is LazyPlaceholderItem }) || controller.backfill != .idle,
            ContinuousClock.now < waveDeadline
        {
            if controller.hasPendingInboxDrain {
                controller.frameDidTick()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!controller.items.contains { $0 is LazyPlaceholderItem })
        #expect(!controller.hasPendingInboxDrain)
        #expect(!host.needsFrameUpdates)
        #expect(controller.backfill == .idle)
        #expect(controller.backfillGeneration <= genAfterFirstBatch + 2)
    }

    @Test func preparedCacheEvictsFarthestFirstAndProtectsEndpoints() {
        struct SizedPrepared: DisplayPreparedItem {
            let size = CGSize(width: 400, height: 100)
            let retainedBytes: Int
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
        }

        let key = LayoutKey(contentVersion: 0, width: 400, themeVersion: 0)
        var cache = PreparedCache(byteBudget: 400)
        var frames: [String: CGRect] = [:]
        for i in 0..<8 {
            let id = "item-\(i)"
            frames[id] = CGRect(x: 0, y: CGFloat(i) * 100, width: 400, height: 100)
            cache.insert(PreparedEntry(itemID: id, key: key, content: SizedPrepared(retainedBytes: 100)))
        }
        // Keep range covers item-0 (0..100) and item-1 (100..200); protect item-7 as selection end.
        let evicted = cache.trim(protecting: ("item-7", nil), keepRange: 0...150) { frames[$0] }
        let evictedIDs = Set(evicted.map(\.itemID))
        // Budget 400 -> 75% target 300 -> must evict 5 items (items 6, 5, 4, 3, 2) while keeping 0, 1, 7.
        #expect(evictedIDs == ["item-6", "item-5", "item-4", "item-3", "item-2"])
        #expect(Set(cache.entries.keys) == ["item-0", "item-1", "item-7"])
        #expect(cache.bytes == 300)
    }

    /// UIKit asks how far a selection is from the start, which may not take the text of the rows after it.
    @Test func distancesAskOnlyTheRowsUpToThem() {
        final class Asked: Sendable { let rows = Mutex<Set<String>>([]) }
        struct Row: SelectableDisplayItem {
            let id: String
            let asked: Asked
            func isContentEqual(to other: any DisplayItem) -> Bool { id == other.id }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 20)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem {
                TextItem(id: id, text: id).prepare(for: constraint, context: context, previous: previous)
            }
            func selectableUTF16Length(context: DisplayContext) -> Int? {
                asked.rows.withLock { _ = $0.insert(id) }
                return id.utf16.count
            }
            func selectableText(context: DisplayContext) -> String? { id }
        }
        let asked = Asked()
        let controller = DisplayController()
        controller.setItems((0..<1_000).map { Row(id: "\($0)", asked: asked) })
        #expect(asked.rows.withLock { $0 }.isEmpty)
        let distance = controller.offset(from: TextPosition(itemID: "0", offset: 0), to: TextPosition(itemID: "20", offset: 1))
        #expect(distance == (0..<20).reduce(1) { $0 + "\($1)".utf16.count + 1 })
        #expect(asked.rows.withLock { $0 } == Set((0..<20).map { "\($0)" }))
    }

    @Test func updateAndReplacePreparedStampsPostUpdateKeyAndAvoidsTextFallback() async throws {
        final class Counter: Sendable {
            let calls = Mutex<Int>(0)
        }
        final class FlagBox: Sendable {
            let onMain = Mutex<Bool?>(nil)
        }
        final class DeinitProbe: Sendable {
            let box: FlagBox
            init(_ box: FlagBox) { self.box = box }
            deinit { box.onMain.withLock { $0 = Thread.isMainThread } }
        }
        struct TrackedItem: SelectableDisplayItem, Equatable {
            let id: String
            let text: String
            let fallbackCalls: Counter

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.id == rhs.id && lhs.text == rhs.text
            }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 24)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext,
                previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem {
                Prepared(text: text, width: constraint.width, probe: nil)
            }
            func selectableUTF16Length(context: DisplayContext) -> Int? {
                fallbackCalls.calls.withLock { $0 += 1 }
                return text.utf16.count
            }
            func selectableText(context: DisplayContext) -> String? {
                fallbackCalls.calls.withLock { $0 += 1 }
                return text
            }
            struct Prepared: SelectablePreparedItem {
                let text: String
                let width: CGFloat
                let probe: DeinitProbe?
                var size: CGSize { CGSize(width: width, height: 30) }
                var textSegments: [TextSegment] { [] }
                var selectableString: String { text }
                var selectableLength: Int { text.utf16.count }
                func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
            }
        }

        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(400)
        let fallbackCalls = Counter()
        let firstDroppedOnMain = FlagBox()
        let firstItem = TrackedItem(id: "r0", text: "hello world", fallbackCalls: fallbackCalls)
        controller.replaceItems(
            0..<0, with: [firstItem],
            prepared: [
                "r0": TrackedItem.Prepared(text: "hello world", width: 400, probe: DeinitProbe(firstDroppedOnMain))
            ])
        #expect(controller.preparedEntry(forItemID: "r0")?.key == controller.currentKey(forItemAt: 0))

        // Select inside r0, then update with `prepared:`: must stamp post-update version,
        // read selectableString from `prepared:` (zero fallback calls), and drop old entry off-main.
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "r0", offset: 0),
                focus: TextPosition(itemID: "r0", offset: 5)))
        let versionBefore = controller.currentKey(forItemAt: 0).contentVersion
        let updatedItem = TrackedItem(id: "r0", text: "hello world!", fallbackCalls: fallbackCalls)
        controller.updateItems(
            [(0, updatedItem)],
            prepared: ["r0": TrackedItem.Prepared(text: "hello world!", width: 400, probe: nil)])
        #expect(controller.preparedEntry(forItemID: "r0")?.key == controller.currentKey(forItemAt: 0))
        #expect(controller.preparedEntry(forItemID: "r0")?.key.contentVersion != versionBefore)
        #expect(fallbackCalls.calls.withLock { $0 } == 0)
        #expect(controller.selectedText() == "hello")

        let deadline = ContinuousClock.now + .seconds(60)
        while firstDroppedOnMain.onMain.withLock({ $0 }) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(firstDroppedOnMain.onMain.withLock { $0 } == false)
    }

    @Test func repeatedDetachAndAttachBeforeTheFirstRevealKeepsBackfillRunning() async throws {
        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 400)))
        let placeholders: [any DisplayItem] =
            (0..<5).map { TestTextItem(id: "v\($0)", text: "v\($0)") }
            + (0..<12).map { i in
                LazyPlaceholderItem(
                    id: "p\(i)", groupID: "g\(i)", sourceText: "src",
                    expandedParts: ["expanded \(i)"], estimated: 120)
            }
        controller.setItems(placeholders)
        controller.attach(host)
        controller.detach(host)
        controller.attach(host)
        controller.detach(host)
        controller.attach(host)
        let deadline = ContinuousClock.now + .seconds(60)
        while controller.items.contains(where: { $0 is LazyPlaceholderItem }),
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.items.contains { $0 is LazyPlaceholderItem })
    }

    @Test func detachReleasesOffscreenEntriesThatReportNoBytes() {
        let zeroCtrl = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        let zeroHost = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 200)))
        zeroCtrl.attach(zeroHost)
        let zeroItems: [any DisplayItem] = (0..<200).map { TestTextItem(id: "z\($0)", text: "z\($0)") }
        var zeroPrep: [String: any DisplayPreparedItem] = [:]
        for item in zeroItems { zeroPrep[item.id] = EmptyPreparedItem(width: 400, height: 40) }
        zeroCtrl.replaceItems(0..<0, with: zeroItems, prepared: zeroPrep)
        #expect(zeroCtrl.preparedCount == 200)
        zeroCtrl.detach(zeroHost)
        #expect(zeroCtrl.preparedCount < 40)
    }

    @Test func resizingAtTheTopKeepsTheTopPaddingVisible() {
        let topCtrl = DisplayController(
            configuration: DisplayConfiguration(
                laysOutItems: false,
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
        let topHost = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 400)))
        let padded: [any DisplayItem] = (0..<30).map {
            TextItem(id: "pad\($0)", text: "Padded item \($0) wrapping text.", insets: DisplayEdgeInsets(all: 16))
        }
        topCtrl.setItems(padded)
        topCtrl.attach(topHost)
        let p0 = padded[0].prepare(
            for: DisplaySizeConstraint(width: 500), context: topCtrl.context, previous: nil)
        topCtrl.storePreparedItem(
            PreparedEntry(itemID: "pad0", key: topCtrl.currentKey(forItemAt: 0), content: p0))
        topHost.viewport = DisplayViewport(size: CGSize(width: 360, height: 400))
        topCtrl.viewportDidChange()
        #expect(topHost.viewportTop == 0)
    }

    @Test func wordAndParagraphRangesClampNegativeOffsets() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setItems([TextItem(id: "pad0", text: "Padded item 0 wrapping text.")])
        #expect(controller.wordRange(around: TextPosition(itemID: "pad0", offset: -5)) != nil)
        #expect(controller.paragraphRange(around: TextPosition(itemID: "pad0", offset: -5)) != nil)
    }

    @Test func infiniteWidthsEstimateAndLayOutOneColumn() {
        let est = TextItem(id: "inf", text: "hello").estimatedSize(
            for: DisplaySizeConstraint(width: .infinity), context: DisplayController().context)
        #expect(est.height > 0)
        var wf = WaterfallLayout(
            columns: .adaptive(minimumWidth: 150), rowSpacing: 12,
            insets: DisplayEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
        wf.setViewportWidth(.infinity)
        #expect(wf.columnMetrics(for: .infinity).count == 1)
        wf.setViewportWidth(400)
        wf.replaceSizes(in: 0..<0, with: [])
        #expect(wf.contentSize.height == 20)
    }

    @Test func selectionContextListsOnlyItemsWithSelectedText() throws {
        let selCtrl = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        selCtrl.setItems([
            TestTextItem(id: "s0", text: "alpha", groupID: "g0"),
            TestTextItem(id: "s1", text: "", groupID: "g1"),
            TestTextItem(id: "s2", text: "skip", groupID: "g2", isSelectable: false),
            TestTextItem(id: "s3", text: "beta", groupID: "g3"),
            TestTextItem(id: "s4", text: "gamma", groupID: "g4"),
        ])
        selCtrl.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "s0", offset: 5),
                focus: TextPosition(itemID: "s4", offset: 0)))
        let ctx = try #require(selCtrl.selectionContext())
        #expect(ctx.itemIDs == ["s3"])
        #expect(ctx.groupIDs == ["g3"])
    }

    @Test func verticalOnlyLiveResizeKeepsOverdrawAndDoesNotRebuildBackfill() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 300)))
        host.deliversFrameTicks = true
        let items: [any DisplayItem] = (0..<25).map { TestTextItem(id: "r\($0)", text: "Row \($0)") }
        controller.setItems(items)
        controller.attach(host)
        let deadline = ContinuousClock.now + .seconds(60)
        while !host.isContentVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.isContentVisible)

        let genBefore = controller.backfillGeneration
        host.inLiveResize = true
        host.viewport = DisplayViewport(size: CGSize(width: 500, height: 420))
        controller.viewportDidChange()
        #expect(!controller.isResizing)
        #expect(controller.backfillGeneration == genBefore)

        // Switching to a width change during the same live resize engages width-resize mode.
        host.viewport = DisplayViewport(size: CGSize(width: 420, height: 420))
        controller.viewportDidChange()
        #expect(controller.isResizing)
        host.inLiveResize = false
        controller.liveResizeDidEnd()
        #expect(!controller.isResizing)
    }

    @Test func backfillBelowKeptBandUpdatesHeightWithoutRePlacing() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 200)))
        // 80 tall items: items near the bottom are well past `keptScreensBelow` (4 screens = 800 pt).
        let items: [any DisplayItem] = (0..<80).map {
            TestTextItem(id: "r\($0)", text: "Row \($0) " + String(repeating: "word ", count: 25))
        }
        controller.setItems(items)
        controller.attach(host)
        let revealDeadline = ContinuousClock.now + .seconds(60)
        while !host.isContentVisible, ContinuousClock.now < revealDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.isContentVisible)

        let placementsAfterReveal = host.placementRequests
        let heightBefore = host.documentHeight
        controller.setSizes(["r79": CGSize(width: 500, height: 240)])
        #expect(host.documentHeight != heightBefore)
        #expect(host.placementRequests == placementsAfterReveal)
    }

    @Test func updateItemsFarApartWithSelectAllNotifiesOnceAndUpdatesSelection() {
        let controller = DisplayController(
            configuration: DisplayConfiguration(laysOutItems: false),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 300)))
        controller.attach(host)
        let items: [any DisplayItem] = (0..<200).map { TestTextItem(id: "r\($0)", text: "row \($0) end") }
        controller.setItems(items)
        controller.selectAll()

        let ref = DisplayController(
            configuration: DisplayConfiguration(laysOutItems: false),
            appearance: .testAppearance)
        ref.setItems(items)
        ref.selectAll()

        let newFirst = TestTextItem(id: "r0", text: "row 0 updated end")
        let newLast = TestTextItem(id: "r199", text: "row 199 updated end")
        ref.updateItems([(0, newFirst)])
        ref.updateItems([(199, newLast)])

        let willBefore = host.selectedTextWillChangeCount
        let didBefore = host.selectedTextDidChangeCount
        controller.updateItems([(0, newFirst), (199, newLast)])
        #expect(host.selectedTextWillChangeCount == willBefore + 1)
        #expect(host.selectedTextDidChangeCount == didBefore + 1)
        #expect(controller.selection == ref.selection)
        #expect(controller.selectedText() == ref.selectedText())
    }

    @Test func boundedBackfillWarmsKeptBandOnlyAndPrunesScrollableOffsets() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        host.deliversFrameTicks = true
        let count = 300
        let items: [any DisplayItem] = (0..<count).map {
            TestTextItem(id: "n\($0)", text: "Row \($0) bounded backfill content")
        }
        controller.setItems(items)
        controller.attach(host)
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            if host.needsFrameUpdates || controller.hasPendingInboxDrain { controller.frameDidTick() }
            if host.isContentVisible, case .idle = controller.backfill, !controller.hasPendingInboxDrain {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Items inside keptBand (0...1200 pt) are measured; far tail items are left at estimate.
        #expect(controller.measuredItemSizes["n0"] != nil)
        #expect(controller.measuredItemSizes["n299"] == nil)
        #expect(controller.measuredItemSizes.count < count)

        // Scrollable region offsets are pruned for removed IDs and kept for surviving IDs.
        controller.scrollableRegionOffsets["n0"] = 42
        controller.scrollableRegionOffsets["n1"] = 84
        controller.replaceItems(1..<2, with: [])
        #expect(controller.scrollableRegionOffsets["n0"] == 42)
        #expect(controller.scrollableRegionOffsets["n1"] == nil)
        controller.setItems([TestTextItem(id: "n2", text: "Only n2")])
        #expect(controller.scrollableRegionOffsets["n0"] == nil)
    }

    @Test func updateItemsBelowKeptBandSkipsPlacementUnlessSizesHitVisibleItem() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        let items: [any DisplayItem] = (0..<200).map {
            TestTextItem(id: "u\($0)", text: "Row \($0)")
        }
        controller.setItems(items)
        controller.attach(host)
        let deadline = ContinuousClock.now + .seconds(60)
        while !host.isContentVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        let placementsBefore = host.placementRequests
        controller.updateItems([(199, TestTextItem(id: "u199", text: "Updated tail"))])
        #expect(host.placementRequests == placementsBefore)

        // If `sizes` includes a visible item, placement must NOT be skipped.
        controller.updateItems(
            [(199, TestTextItem(id: "u199", text: "Updated tail 2"))],
            sizes: ["u0": CGSize(width: 400, height: 120)])
        #expect(host.placementRequests > placementsBefore)
    }

    @Test func firstColumnSelectionRectMatchesColumnSelectionRectsFirst() {
        for layout in [ListLayout() as any DisplayLayout, WaterfallLayout(columns: .fixed(2))] {
            let controller = DisplayController(
                configuration: DisplayConfiguration(layout: layout, laysOutItems: false),
                appearance: .testAppearance)
            controller.setViewportWidth(500)
            let items: [any DisplayItem] = (0..<20).map {
                TestTextItem(id: "c\($0)", text: "Card \($0) selectable content here")
            }
            controller.setItems(items)
            for (i, item) in items.enumerated() {
                let key = controller.currentKey(forItemAt: i)
                controller.storePreparedItem(
                    PreparedEntry(
                        itemID: item.id, key: key,
                        content: item.prepare(for: key.constraint, context: controller.context, previous: nil)))
            }
            let start = TextPosition(itemID: "c2", offset: 3)
            let end = TextPosition(itemID: "c15", offset: 10)
            #expect(
                controller.columnSelectionRects(from: start, to: end, firstOnly: true).first?.rect
                    == controller.columnSelectionRects(from: start, to: end).first?.rect)
        }
    }

    @Test func reattachBeforeLayoutRestartsBackfillAfterDetachWithNilViewport() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let hostA = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        let items: [any DisplayItem] = (0..<80).map { TestTextItem(id: "r\($0)", text: "Row \($0)") }
        controller.setItems(items)
        controller.attach(hostA)
        let revealDeadline = ContinuousClock.now + .seconds(60)
        while !hostA.isContentVisible, ContinuousClock.now < revealDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Jump, collapse hostA's viewport to nil, and detach.
        controller.jumpToEnd()
        hostA.viewport = nil
        controller.detach(hostA)

        // Re-attach a new host whose viewport is initially nil (pre-layout), then assign the same width.
        let hostB = FakeDisplayHost(viewport: nil)
        hostB.deliversFrameTicks = true
        controller.attach(hostB)
        #expect(!hostB.needsFrameUpdates)  // Nothing hostA wanted leaks onto hostB.
        hostB.viewport = DisplayViewport(size: CGSize(width: 400, height: 300))
        controller.viewportDidChange()
        let settleDeadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < settleDeadline {
            if hostB.needsFrameUpdates || controller.hasPendingInboxDrain { controller.frameDidTick() }
            if controller.backfill == .idle, !controller.hasPendingInboxDrain,
                controller.measuredItemSizes["r79"] != nil
            {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Reattaching restarts backfill for hostB's restored keptBand around the end of the list.
        #expect(controller.measuredItemSizes["r79"] != nil)
        #expect(controller.measuredItemSizes["r50"] != nil)
        #expect(controller.backfill == .idle)
    }

    @Test func narrowViewportWithZeroItemWidthDoesNotStartRevealTimeout() {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: ListLayout(horizontalPadding: 20),
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        controller.setItems([TestTextItem(id: "a", text: "Hello")])
        // Width 30 <= 2 * 20 horizontal padding -> itemWidth == 0.
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 30, height: 300)))
        controller.attach(host)
        #expect(controller.itemWidth == 0)
        #expect(controller.isAwaitingInitialAlignment)
        #expect(controller.reveal?.clockStart == nil)
    }

    @Test func boundedBackfillConvergesAcrossMutationsAndScroll() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 300)))
        host.deliversFrameTicks = true
        let initialCount = 250
        let items: [any DisplayItem] = (0..<initialCount).map {
            TestTextItem(id: "m\($0)", text: "Row \($0) bounded backfill test item")
        }
        controller.setItems(items)
        controller.attach(host)
        try await runFrames(controller, host) {
            host.isContentVisible && controller.backfill == .idle && !controller.hasPendingInboxDrain
        }
        #expect(controller.measuredItemSizes["m0"] != nil)
        #expect(controller.measuredItemSizes["m249"] == nil)

        // Mutating an item inside keptBand and inserting one inside keptBand re-warms them.
        controller.updateItems([
            (10, TestTextItem(id: "m10", text: "Updated item 10 with longer text")),
            (initialCount - 1, TestTextItem(id: "m\(initialCount - 1)", text: "Updated tail")),
        ])
        controller.replaceItems(
            20..<20, with: [TestTextItem(id: "inserted-20", text: "Inserted mid-list")])
        try await runFrames(controller, host) {
            controller.measuredItemSizes["m10"] != nil
                && controller.measuredItemSizes["inserted-20"] != nil
                && controller.backfill == .idle
        }
        #expect(controller.measuredItemSizes["m10"] != nil)
        #expect(controller.measuredItemSizes["inserted-20"] != nil)
        #expect(controller.measuredItemSizes["m249"] == nil)

        // Scrolling to the bottom warms the tail region.
        let bottom = max(0, controller.layout.totalHeight - 300)
        host.simulateReaderScroll(to: bottom, controller: controller)
        try await runFrames(controller, host) {
            controller.measuredItemSizes["m249"] != nil && controller.backfill == .idle
        }
        #expect(controller.measuredItemSizes["m249"] != nil)
    }

    @Test func liveScrollCreditPolicy() {
        var credit = ScrollFollowPolicy.LiveScrollCredit()
        // Growth before the first pixel of a downward drag still counts once moving down.
        credit.noteEndChange(oldEnd: 700, newEnd: 760, anchorShift: 0)
        #expect(!credit.shouldReattach(top: 690, endTop: 760))
        credit.noteReaderMove(from: 200, to: 690, endTop: 760)
        #expect(credit.shouldReattach(top: 690, endTop: 760))
        #expect(!credit.shouldReattach(top: 670, endTop: 760))

        // Anchor shift from a prepend cancels out the matching end growth.
        var prepend = ScrollFollowPolicy.LiveScrollCredit()
        prepend.noteReaderMove(from: 200, to: 400, endTop: 700)
        prepend.noteEndChange(oldEnd: 700, newEnd: 950, anchorShift: 250)
        #expect(prepend.growth == 0)
        #expect(!prepend.shouldReattach(top: 650, endTop: 950))

        // Pulling up clears credit and ignores subsequent growth even after a tiny downward jitter.
        var pulledUp = ScrollFollowPolicy.LiveScrollCredit()
        pulledUp.noteReaderMove(from: 700, to: 690, endTop: 700)
        pulledUp.noteEndChange(oldEnd: 700, newEnd: 1200, anchorShift: 0)
        pulledUp.noteReaderMove(from: 690, to: 692, endTop: 1200)
        #expect(pulledUp.growth == 0)
        #expect(!pulledUp.shouldReattach(top: 692, endTop: 1200))

        // Document shrink clamps credit at zero.
        var shrunk = ScrollFollowPolicy.LiveScrollCredit()
        shrunk.noteReaderMove(from: 200, to: 500, endTop: 700)
        shrunk.noteEndChange(oldEnd: 700, newEnd: 750, anchorShift: 0)
        shrunk.noteEndChange(oldEnd: 750, newEnd: 600, anchorShift: 0)
        #expect(shrunk.growth == 0)
    }

    @Test func streamingMomentumCreditReattachesOnDownwardFlingOnly() {
        let config = DisplayConfiguration(
            layout: ListLayout(maxWidth: 760, horizontalPadding: 16),
            laysOutItems: false,
            scrollBehavior: .bottomPinned)
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 640, height: 300)))
        var readerEvents: [ScrollFollowPolicy.ReaderScroll] = []
        controller.onReaderScroll = { readerEvents.append($0) }
        let initial = (0..<20).map { TestTextItem(id: "m\($0)", text: "Message \($0)") }
        controller.setItems(
            initial,
            measuredSizes: Dictionary(
                uniqueKeysWithValues: initial.map { ($0.id, CGSize(width: 608, height: 50)) }))
        controller.attach(host)
        #expect(host.viewportTop == 700)
        #expect(controller.isFollowing)

        // Detach by scrolling up to y=200.
        host.simulateReaderScroll(to: 200, controller: controller)
        #expect(!controller.isFollowing)

        // Fling down toward the old end (700) while streaming appends +300 pt (new end = 1000).
        host.isLiveScrolling = true
        host.simulateReaderScroll(to: 450, controller: controller)
        let streamed = (20..<26).map { TestTextItem(id: "m\($0)", text: "Streamed \($0)") }
        controller.replaceItems(
            20..<20, with: streamed,
            sizes: Dictionary(
                uniqueKeysWithValues: streamed.map { ($0.id, CGSize(width: 608, height: 50)) }))
        host.simulateReaderScroll(to: 690, controller: controller)
        // Must not fight the active gesture before it settles.
        #expect(!controller.isFollowing)
        #expect(host.viewportTop == 690)

        readerEvents.removeAll()
        host.isLiveScrolling = false
        controller.liveScrollDidEnd()
        #expect(controller.isFollowing)
        #expect(host.viewportTop == 1000)
        #expect(readerEvents == [.reachedEnd])

        // Pulling UP 10 pt from the bottom while streaming +200 pt must stay detached on release.
        host.isLiveScrolling = true
        host.simulateReaderScroll(to: 990, controller: controller)
        #expect(!controller.isFollowing)
        controller.setSizes(["m25": CGSize(width: 608, height: 250)])
        host.isLiveScrolling = false
        controller.liveScrollDidEnd()
        #expect(!controller.isFollowing)
        #expect(host.viewportTop == 990)

        // Prepending +300 pt above the reader during a downward fling does not fabricate credit.
        host.simulateReaderScroll(to: 400, controller: controller)
        host.isLiveScrolling = true
        host.simulateReaderScroll(to: 500, controller: controller)
        let older = (0..<6).map { TestTextItem(id: "old\($0)", text: "Older \($0)") }
        controller.replaceItems(
            0..<0, with: older,
            sizes: Dictionary(
                uniqueKeysWithValues: older.map { ($0.id, CGSize(width: 608, height: 50)) }))
        // Anchor shifted viewport 500 -> 800; new end is 1500.
        #expect(host.viewportTop == 800)
        host.simulateReaderScroll(to: 900, controller: controller)
        host.isLiveScrolling = false
        controller.liveScrollDidEnd()
        #expect(!controller.isFollowing)
        #expect(host.viewportTop == 900)

        // Active non-empty selection suppresses momentum credit reattach.
        let endBeforeSelection = controller.endTop(DisplayViewport(size: CGSize(width: 640, height: 300)))
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "m10", offset: 0),
                focus: TextPosition(itemID: "m10", offset: 5)))
        host.isLiveScrolling = true
        host.simulateReaderScroll(to: endBeforeSelection - 100, controller: controller)
        controller.setSizes(["m25": CGSize(width: 608, height: 450)])
        host.simulateReaderScroll(to: endBeforeSelection - 10, controller: controller)
        host.isLiveScrolling = false
        controller.liveScrollDidEnd()
        #expect(!controller.isFollowing)
    }

    @Test func trailingEdgeProximityFiresOncePerEntry() {
        let config = DisplayConfiguration(
            laysOutItems: false,
            scrollBehavior: .default)
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 300)))
        var trailingHits = 0
        controller.onNearTrailingEdge = { trailingHits += 1 }
        let items = (0..<40).map { TestTextItem(id: "x\($0)", text: "Item \($0)") }
        controller.setItems(
            items,
            measuredSizes: Dictionary(
                uniqueKeysWithValues: items.map { ($0.id, CGSize(width: 600, height: 50)) }))
        controller.attach(host)

        // Starts at top (total 2000, viewport 300 -> distance 1700 >= 300).
        #expect(trailingHits == 0)

        // Enter within one screen (300 pt) of bottom: 2000 - (1450 + 300) = 250 < 300.
        host.simulateReaderScroll(to: 1450, controller: controller)
        #expect(trailingHits == 1)
        host.simulateReaderScroll(to: 1600, controller: controller)
        #expect(trailingHits == 1)

        // Leave and re-enter -> fires once more.
        host.simulateReaderScroll(to: 800, controller: controller)
        host.simulateReaderScroll(to: 1500, controller: controller)
        #expect(trailingHits == 2)
    }

    /// A fling ends at the end if it passed where the end would be without what streamed in meanwhile. Rows that only
    /// get their real heights, however wrong the guesses were, neither help nor hinder that.
    @Test(arguments: 0..<60)
    func aFlingFollowsAgainOnlyPastTheEndItAimedAt(seed: UInt64) {
        var rng = TestRNG(seed: seed)
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .bottomPinned))
        let viewport = DisplayViewport(size: CGSize(width: 600, height: 300))
        let host = FakeDisplayHost(viewport: viewport)
        func row(_ id: String) -> GuessedRow {
            GuessedRow(id: id, guess: CGFloat(rng.int(in: 20..<600)), height: CGFloat(rng.int(in: 20..<600)))
        }
        let hasGroups = rng.chance(50)
        var items: [any DisplayItem] = (0..<40).map { index in
            guard hasGroups, index % 3 == 1 else { return row("\(index)") }
            return GuessedRows(id: "\(index)", guess: 50, rows: (0..<4).map { row("\(index)#\($0)") })
        }
        items.append(row("end"))
        controller.setItems(items)
        controller.attach(host)
        controller.reveal?.clockStart = .now - .seconds(5)
        controller.alignInitialIfPossible()
        controller.scrollToItem("\(rng.int(in: 0..<13) * 3)")
        #expect(!controller.isFollowing)

        host.isLiveScrolling = true
        for step in 0..<rng.int(in: 1..<25) {
            if rng.chance(30) {
                let new = row("new\(step)")
                // Parts of a group that opened can't be told from a row that came without its height.
                let sizes = hasGroups || rng.chance(50) ? [new.id: CGSize(width: 600, height: new.height)] : [:]
                controller.replaceItems(controller.items.count..<controller.items.count, with: [new], sizes: sizes)
            }
            let top = min(controller.viewportTop + CGFloat(rng.int(in: 1..<1_500)), controller.endTop(viewport))
            host.simulateReaderScroll(to: top, controller: controller)
            controller.ensureVisibleItemsReady(in: controller.viewRect(viewport))
        }
        func bottom(_ index: Int) -> CGFloat { controller.layout.frame(forItemAt: index).maxY }
        let growth = bottom(controller.items.count - 1) - bottom(controller.index(forItemID: "end") ?? 0)
        let (top, end) = (controller.viewportTop, controller.endTop(viewport))
        let follows = controller.isFollowing || (growth > 0 && end - growth - top <= ScrollFollowPolicy.nearEndDistance)

        host.isLiveScrolling = false
        controller.liveScrollDidEnd()
        #expect(controller.isFollowing == follows, "at \(top), end \(end), of which \(growth) are new")
        #expect(controller.viewportTop == (follows ? controller.endTop(viewport) : top))
    }

    /// A long page takes its edge away from the reader, who can be back there in one jump. A short one leaves them
    /// there, maybe with nothing to scroll, so the app has to hear at once that they need another.
    @Test(arguments: [true, false], [40, 10, 5, 1])
    func anEdgeFiresAgainAfterEachPage(isLeading: Bool, rows: Int) {
        let controller = DisplayController(
            configuration: DisplayConfiguration(laysOutItems: false, scrollBehavior: .default))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 300)))
        var hits = 0
        func add(_ ids: [String], replacing count: Int = 0) {
            let items = ids.map { TestTextItem(id: $0, text: "Item") }
            let end = controller.items.count
            controller.replaceItems(
                isLeading ? 0..<count : end - count..<end, with: items,
                sizes: Dictionary(uniqueKeysWithValues: ids.map { ($0, CGSize(width: 600, height: 50)) }))
        }
        func visitEdge() {
            host.simulateReaderScroll(to: isLeading ? 0 : host.documentHeight - 300, controller: controller)
        }
        add((0..<40).map { "\($0)" })
        controller.attach(host)
        host.simulateReaderScroll(to: 850, controller: controller)
        if isLeading { controller.onNearLeadingEdge = { hits += 1 } } else { controller.onNearTrailingEdge = { hits += 1 } }
        for page in 1...8 {
            visitEdge()
            #expect(hits == page, "after \(page - 1) pages of \(rows)")
            visitEdge()
            #expect(hits == page)
            add((0..<rows).map { "\(page).\($0)" })
        }
        visitEdge()

        // What comes at the other edge isn't a page of this one.
        let before = hits
        let end = controller.items.count
        controller.replaceItems(
            isLeading ? end..<end : 0..<0, with: [TestTextItem(id: "other", text: "Item")],
            sizes: ["other": CGSize(width: 600, height: 50)])
        visitEdge()
        #expect(hits == before)

        // Other items altogether have their own pages.
        controller.setItems([TestTextItem(id: "new", text: "Item")])
        #expect(hits == before + 1)
    }

    /// A row that shows the app is loading, and goes when nothing came, must not have it load again: that would never
    /// end. With the reader 20 or 280 points from the edge, the row does and doesn't leave that near.
    @Test(arguments: [true, false], [20, 280] as [CGFloat])
    func aLoadingRowIsNoPage(isLeading: Bool, distance: CGFloat) {
        let controller = DisplayController(
            configuration: DisplayConfiguration(laysOutItems: false, scrollBehavior: .default))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 300)))
        var hits = 0
        func set(_ ids: [String]) {
            let ids = isLeading ? ids.reversed() : ids
            controller.setItems(
                ids.map { TestTextItem(id: $0, text: "Item") },
                measuredSizes: Dictionary(uniqueKeysWithValues: ids.map { ($0, CGSize(width: 600, height: 50)) }))
        }
        var ids = (0..<40).map { "\($0)" }
        set(ids)
        controller.attach(host)
        host.simulateReaderScroll(to: 850, controller: controller)
        let load = {
            hits += 1
            set(ids + ["loading"])
        }
        if isLeading { controller.onNearLeadingEdge = load } else { controller.onNearTrailingEdge = load }
        host.simulateReaderScroll(to: isLeading ? distance : host.documentHeight - 300 - distance, controller: controller)
        #expect(hits == 1)
        set(ids + ["loading"])
        set(ids)
        #expect(hits == 1)
        ids.append("page")
        set(ids)
        #expect(hits <= 2)
        let after = hits
        for _ in 0..<5 { set(ids) }
        #expect(hits == after)
    }

    /// Nobody can scroll a list that is shorter than the view, so nothing else would ask for its next page. Nor would
    /// anything when the real heights turn out much smaller than the guessed ones.
    @Test(arguments: [50, 400] as [CGFloat])
    func aShortListAsksForPagesUntilTheViewIsFull(guess: CGFloat) {
        let controller = DisplayController(
            configuration: DisplayConfiguration(laysOutItems: false, scrollBehavior: .default))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 300)))
        var (asked, page) = (true, 0)
        controller.onNearTrailingEdge = { asked = true }
        controller.attach(host)
        while asked, page < 100 {
            asked = false
            let end = controller.items.count
            controller.replaceItems(
                end..<end, with: [TestTextItem(id: "\(page)", text: "Item")],
                sizes: ["\(page)": CGSize(width: 600, height: guess)])
            controller.setSizes(["\(page)": CGSize(width: 600, height: 50)])
            page += 1
        }
        #expect(controller.layout.totalHeight == 600)
    }

    /// Pages that come at once, and never end, must not keep a jump to the end from getting there.
    @Test func aJumpToTheEndOfAnEndlessListEnds() {
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .default))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 300)))
        var pages = 0
        controller.onNearTrailingEdge = {
            pages += 1
            let end = controller.items.count
            guard pages < 1_000 else { return }
            controller.replaceItems(
                end..<end, with: (0..<20).map { GuessedRow(id: "\(pages).\($0)", guess: 20, height: 50) })
        }
        controller.setItems((0..<20).map { GuessedRow(id: "\($0)", guess: 20, height: 50) })
        controller.attach(host)
        controller.reveal?.clockStart = .now - .seconds(5)
        controller.alignInitialIfPossible()
        controller.jumpToEnd()
        #expect(pages > 0 && pages < 5)
    }

    /// The first screen shows after a second even if its rows aren't ready. Their real heights must not move the target.
    @Test(arguments: [DisplayScrollAlignment.top, .center, .bottom])
    func aLateFirstScreenOpensAtItsItem(alignment: DisplayScrollAlignment) {
        for seed in 0..<20 {
            var rng = TestRNG(seed: UInt64(seed))
            let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .default))
            func row(_ id: String) -> GuessedRow {
                GuessedRow(id: id, guess: CGFloat(rng.int(in: 20..<200)), height: CGFloat(rng.int(in: 20..<200)))
            }
            controller.setItems(
                (0..<60).map { index -> any DisplayItem in
                    guard index % 3 == 1 else { return row("\(index)") }
                    return GuessedRows(id: "\(index)", guess: 50, rows: (0..<4).map { row("\(index)#\($0)") })
                })
            let viewport = DisplayViewport(size: CGSize(width: 600, height: 500))
            let host = FakeDisplayHost(viewport: viewport)
            let id = "\(rng.int(in: 6..<14) * 3)"
            controller.scrollToItem(id, alignment: alignment)
            controller.attach(host)
            controller.reveal?.clockStart = .now - .seconds(5)
            controller.alignInitialIfPossible()
            #expect(!controller.isAwaitingInitialAlignment)
            controller.ensureVisibleItemsReady(in: controller.viewRect(viewport))
            let frame = controller.index(forItemID: id).map { controller.layout.frame(forItemAt: $0) } ?? .null
            let expected: CGFloat =
                switch alignment {
                case .top: frame.minY
                case .center: frame.midY - viewport.visibleHeight / 2
                case .bottom: frame.maxY - viewport.visibleHeight
                }
            #expect(abs(host.viewportTop - min(max(0, expected), controller.endTop(viewport))) < 0.01, "seed \(seed)")
        }
    }

    @Test func scrollToItemAlignmentsMatchReferenceFormula() {
        var rng = TestRNG(seed: 0xA116_1101)
        let controller = DisplayController(
            configuration: DisplayConfiguration(laysOutItems: false, scrollBehavior: .default))
        let viewport = DisplayViewport(size: CGSize(width: 500, height: 300))
        let host = FakeDisplayHost(viewport: viewport)
        let items = (0..<60).map { TestTextItem(id: "r\($0)", text: "Row \($0)") }
        let sizes = Dictionary(
            uniqueKeysWithValues: items.map {
                ($0.id, CGSize(width: 500, height: CGFloat(rng.int(in: 20..<450))))
            })
        controller.setItems(items, measuredSizes: sizes)
        controller.attach(host)

        let alignments: [DisplayScrollAlignment] = [.top, .center, .bottom]
        let end = controller.endTop(viewport)
        for _ in 0..<150 {
            let idx = rng.int(in: 0..<items.count)
            let alignment = rng.pick(alignments)
            let offset = CGFloat(rng.int(in: -40..<41))
            controller.scrollToItem(items[idx].id, alignment: alignment, offset: offset)
            let frame = controller.layout.frame(forItemAt: idx)
            let base: CGFloat =
                switch alignment {
                case .top: frame.minY
                case .center: frame.midY - viewport.visibleHeight / 2
                case .bottom: frame.maxY - viewport.visibleHeight
                }
            let expected = min(max(0, base + offset), end)
            #expect(abs(host.viewportTop - expected) < 0.01)
        }
    }

    @Test func setItemsAutoRoutingMatchesExplicitIncrementalAPIs() {
        var rng = TestRNG(seed: 0x5E71_7E11)
        let config = DisplayConfiguration(laysOutItems: false, scrollBehavior: .default)
        let routed = DisplayController(configuration: config)
        let explicit = DisplayController(configuration: config)
        let hostA = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 300)))
        let hostB = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 300)))
        var nextID = 0
        func makeItem(_ text: String, group: String? = nil) -> TestTextItem {
            nextID += 1
            let id = "i\(nextID)"
            return TestTextItem(id: id, text: text, groupID: group ?? id)
        }
        var current: [TestTextItem] = (0..<30).map { makeItem("row \($0)") }
        let initialSizes = Dictionary(
            uniqueKeysWithValues: current.map { ($0.id, CGSize(width: 500, height: 50)) })
        routed.setItems(current, measuredSizes: initialSizes)
        explicit.setItems(current, measuredSizes: initialSizes)
        routed.attach(hostA)
        explicit.attach(hostB)
        hostA.simulateReaderScroll(to: 400, controller: routed)
        hostB.simulateReaderScroll(to: 400, controller: explicit)

        for step in 0..<150 {
            let op = rng.int(in: 0..<6)
            switch op {
            case 0:
                // Exact no-op.
                routed.setItems(current)
            case 1 where !current.isEmpty:
                // Single-item in-place update.
                let idx = rng.int(in: 0..<current.count)
                let updated = TestTextItem(
                    id: current[idx].id, text: "edited \(step)",
                    groupID: rng.chance(20) ? "g\(step % 5)" : current[idx].groupID)
                current[idx] = updated
                routed.setItems(current)
                explicit.updateItems([(idx, updated)])
            case 2 where current.count >= 4:
                // Multi-item in-place update.
                let a = rng.int(in: 0..<current.count)
                let b = rng.int(in: 0..<current.count)
                let updatedA = TestTextItem(id: current[a].id, text: "multiA \(step)", groupID: current[a].groupID)
                let updatedB = TestTextItem(id: current[b].id, text: "multiB \(step)", groupID: current[b].groupID)
                current[a] = updatedA
                current[b] = updatedB
                routed.setItems(current)
                explicit.updateItems(a == b ? [(a, updatedB)] : [(a, updatedA), (b, updatedB)])
            case 3:
                // Insert at start, middle, or end.
                let pos = rng.pick([0, current.count / 2, current.count])
                let added = (0..<rng.int(in: 1..<5)).map { makeItem("ins \(step)_\($0)") }
                current.insert(contentsOf: added, at: pos)
                routed.setItems(current)
                explicit.replaceItems(pos..<pos, with: added)
            case 4 where current.count > 5:
                // Delete a slice.
                let lo = rng.int(in: 0..<(current.count - 2))
                let hi = min(current.count, lo + rng.int(in: 1..<4))
                current.removeSubrange(lo..<hi)
                routed.setItems(current)
                explicit.replaceItems(lo..<hi, with: [])
            default:
                // Reorder or full replace (must fall through cleanly).
                if current.count > 2, rng.chance(50) {
                    current.swapAt(0, current.count - 1)
                } else {
                    current = (0..<rng.int(in: 8..<25)).map { makeItem("fresh \(step)_\($0)") }
                }
                routed.setItems(current)
                explicit.setItems(current)
            }

            #expect(routed.items.map(\.id) == explicit.items.map(\.id), "step \(step)")
            #expect(routed.layout.totalHeight == explicit.layout.totalHeight, "step \(step)")
            #expect(abs(hostA.viewportTop - hostB.viewportTop) < 0.01, "step \(step)")
            #expect(routed.checkInvariants(checkFullIndex: true).isEmpty, "step \(step)")
        }
    }
}

/// A row whose real height is known only once it is prepared.
private struct GuessedRow: DisplayItem, Equatable {
    let id: String
    let guess: CGFloat
    let height: CGFloat

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: guess)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(width: constraint.width, height: height)
    }
}

private struct GuessedRows: ExpandableDisplayItem, Equatable {
    let id: String
    let guess: CGFloat
    let rows: [GuessedRow]

    func expand(context: DisplayContext) -> [any DisplayItem] { rows }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: guess)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(width: constraint.width, height: guess)
    }
}

private struct LinelessItem: SelectableDisplayItem, Equatable {
    let id: String

    func selectableUTF16Length(context: DisplayContext) -> Int? { 5 }
    func selectableText(context: DisplayContext) -> String? { "a + b" }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 40)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        Prepared(size: estimatedSize(for: constraint, context: context))
    }

    nonisolated struct Prepared: SelectablePreparedItem {
        let size: CGSize
        let textSegments: [TextSegment] = []
        let selectableString = "a + b"
        let selectableLength = 5
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
    }
}
