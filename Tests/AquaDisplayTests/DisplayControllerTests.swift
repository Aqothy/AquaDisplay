import CoreGraphics
import Foundation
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
            Dictionary(uniqueKeysWithValues: items.map {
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
        #expect(controller.preparedItems.keys.sorted() == ["a"])
        #expect(controller.itemVersions == [0, 1])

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
        #expect(controller.preparedItems.keys.sorted() == ["a"])
        #expect(controller.itemVersions == [1, 2])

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
        #expect(controller.preparedItems.keys.sorted() == ["a"])
        #expect(controller.itemVersions == [0, 1, 3, 0])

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
        #expect(controller.preparedItems.isEmpty)
        #expect(controller.preparedBytes == 0)
        #expect(controller.itemVersions == [0, 0])

        // Clearing to empty drops everything.
        controller.setItems([])
        #expect(controller.measuredItemSizes.isEmpty)
        #expect(controller.preparedItems.isEmpty)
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
        first.recordMeasuredSizes(sizes)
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
}
