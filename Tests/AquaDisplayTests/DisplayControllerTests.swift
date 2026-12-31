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
            ScrollFollowPolicy.readerScroll(from: 100, to: 100.2, endTop: 500, isNearBottom: false, tolerance: 0.25)
                == nil)
        #expect(
            ScrollFollowPolicy.readerScroll(from: 500, to: 420, endTop: 500, isNearBottom: false, tolerance: 0.25)
                == .awayFromEnd)
        #expect(
            ScrollFollowPolicy.readerScroll(from: 420, to: 490, endTop: 500, isNearBottom: true, tolerance: 0.25)
                == .reachedEnd)
        #expect(
            ScrollFollowPolicy.readerScroll(from: 520, to: 500, endTop: 500, isNearBottom: true, tolerance: 0.25)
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
            let top = CGFloat(rng.int(in: 0..<max(1, Int(controller.layout.totalHeight))))
            let narrowed = controller.readingPlace(atViewportTop: top, replacingRange: range)
            let full = controller.readingPlace(atViewportTop: top)
            controller.replaceItems(range, with: added, sizes: sizes(added))
            #expect(
                narrowed.flatMap { controller.offset(for: $0) } == full.flatMap { controller.offset(for: $0) },
                "step \(step)")
        }
    }

    @Test func setItemsKeepsWhatIsUnchangedAndForgetsTheRest() {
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
    func selectionBandsCoverOnlySelectedCharacters(text: String) throws {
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
                // Up to the start of a line, nothing on it is selected, and the handle is on the line before.
                let before = TextPosition(itemID: places[end].itemID, offset: max(0, places[end].offset - 1))
                let startsLine = try #require(controller.caretRect(for: before)).minY < to.minY
                #expect(startsLine ? last.isEmpty : last.contains { isRTL ? $0.rect.maxX == column.maxX : $0.rect.minX == column.minX })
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

    @Test(arguments: ["set", "replace", "update"])
    func aHeightNoRowCanHaveIsOnePoint(entryPoint: String) {
        for unusable in [CGFloat.infinity, .nan, 0, -5] {
            let sizes = ["a": CGSize(width: 600, height: unusable)]
            let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
            controller.setViewportWidth(600)
            let item = TestTextItem(id: "a", text: "words")
            if entryPoint != "set" { controller.setItems([TestTextItem(id: "a", text: "old")]) }
            switch entryPoint {
            case "set": controller.setItems([item], measuredSizes: sizes)
            case "replace": controller.replaceItems(0..<1, with: [item], sizes: sizes)
            default: controller.updateItems([(0, item)], sizes: sizes)
            }
            #expect(controller.layout.size(at: 0).height == 1, "\(unusable)")
        }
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

    @Test func firstColumnSelectionRectMatchesColumnSelectionRectsFirst() {
        let controller = DisplayController(
            configuration: DisplayConfiguration(laysOutItems: false), appearance: .testAppearance)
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

    @Test func anotherWidthOfTheMarginsKeepsItemsThatStayAsWide() {
        let controller = DisplayController(
            configuration: DisplayConfiguration(layout: ListLayout(maxWidth: 400), laysOutItems: false))
        controller.setViewportWidth(500)
        controller.setItems((0..<3).map { TestTextItem(id: "r\($0)", text: "row \($0)") })
        for index in 0..<3 { controller.storePreparedItem(controller.prepareRequest(forItemAt: index).prepare()) }
        controller.setLayout(ListLayout(maxWidth: 400, horizontalPadding: 20))
        #expect(controller.preparedCount == 3 && controller.hasMeasuredSizes)
        controller.setLayout(ListLayout(maxWidth: 300))
        #expect(controller.preparedCount == 0 && !controller.hasMeasuredSizes)
    }

    @Test func selectionEndsThatAreNotPreparedHaveNoHandles() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(436)
        controller.setItems((0..<4).map { TestTextItem(id: "p\($0)", text: "Card \($0)") })
        for index in 1...2 { controller.storePreparedItem(controller.prepareRequest(forItemAt: index).prepare()) }
        let bands = controller.columnSelectionRects(
            from: TextPosition(itemID: "p0", offset: 0), to: TextPosition(itemID: "p3", offset: 4))
        #expect(!bands.isEmpty && bands.allSatisfy { !$0.isStart && !$0.isEnd })
    }

    @Test func liveScrollCreditPolicy() {
        var credit = ScrollFollowPolicy.LiveScrollCredit()
        // Growth before the first pixel of a downward drag still counts once moving down.
        credit.noteEndChange(oldEnd: 700, newEnd: 760, anchorShift: 0)
        #expect(!credit.shouldReattach(top: 690, endTop: 760))
        credit.noteReaderMove(from: 200, to: 690)
        #expect(credit.shouldReattach(top: 690, endTop: 760))
        #expect(!credit.shouldReattach(top: 670, endTop: 760))

        // Anchor shift from a prepend cancels out the matching end growth.
        var prepend = ScrollFollowPolicy.LiveScrollCredit()
        prepend.noteReaderMove(from: 200, to: 400)
        prepend.noteEndChange(oldEnd: 700, newEnd: 950, anchorShift: 250)
        #expect(prepend.growth == 0)
        #expect(!prepend.shouldReattach(top: 650, endTop: 950))

        // Pulling up clears credit and ignores subsequent growth even after a tiny downward jitter.
        var pulledUp = ScrollFollowPolicy.LiveScrollCredit()
        pulledUp.noteEndChange(oldEnd: 600, newEnd: 700, anchorShift: 0)
        pulledUp.noteReaderMove(from: 700, to: 690)
        pulledUp.noteEndChange(oldEnd: 700, newEnd: 1200, anchorShift: 0)
        pulledUp.noteReaderMove(from: 690, to: 692)
        #expect(pulledUp.growth == 0)
        #expect(!pulledUp.shouldReattach(top: 692, endTop: 1200))

        // Document shrink clamps credit at zero.
        var shrunk = ScrollFollowPolicy.LiveScrollCredit()
        shrunk.noteReaderMove(from: 200, to: 500)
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

    /// While a finger is down, the text under it goes where the finger goes, however slowly, and whatever streams in
    /// meanwhile. It follows the end again only from there, or if the finger lifts near it.
    @Test(arguments: 0..<20)
    func aFingerThatLeavesTheEndKeepsItsText(seed: UInt64) {
        var rng = TestRNG(seed: seed)
        let controller = DisplayController(
            configuration: DisplayConfiguration(laysOutItems: false, scrollBehavior: .bottomPinned))
        let viewport = DisplayViewport(size: CGSize(width: 600, height: 300))
        let host = FakeDisplayHost(viewport: viewport)
        host.scale = 3
        var height: CGFloat = 200
        controller.setItems(
            (0..<20).map { TestTextItem(id: "m\($0)", text: "") },
            measuredSizes: Dictionary(uniqueKeysWithValues: (0..<20).map { ("m\($0)", CGSize(width: 600, height: height)) }))
        controller.attach(host)
        func stream() {
            // Most updates add no line.
            if rng.chance(20) { height += 18 }
            controller.setSizes(["m19": CGSize(width: 600, height: height)])
        }
        host.isLiveScrolling = true
        stream()
        #expect(controller.isFollowing)
        var top = controller.viewportTop
        for step in 0..<60 {
            // One pixel to a few, and back now and then, as a finger shakes.
            let pixels = CGFloat(rng.int(in: 1..<4)) * (step > 2 && rng.chance(20) ? -0.5 : 1)
            top -= pixels.rounded(.up) / 3
            host.simulateReaderScroll(to: top, controller: controller)
            stream()
            #expect(abs(controller.viewportTop - top) < 0.01, "step \(step)")
        }
        #expect(!controller.isFollowing)
        // Up to the end, which it follows from there.
        host.simulateReaderScroll(to: controller.endTop(viewport), controller: controller)
        stream()
        #expect(controller.isFollowing)
        #expect(controller.viewportTop == controller.endTop(viewport))
        // Not quite, but it lifts there.
        host.simulateReaderScroll(to: controller.endTop(viewport) - 20, controller: controller)
        host.simulateReaderScroll(to: controller.endTop(viewport) - 10, controller: controller)
        #expect(!controller.isFollowing)
        host.isLiveScrolling = false
        controller.liveScrollDidEnd()
        #expect(controller.isFollowing)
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
        let follows = controller.isFollowing || end - growth - top <= ScrollFollowPolicy.nearEndDistance

        host.isLiveScrolling = false
        controller.liveScrollDidEnd()
        #expect(controller.isFollowing == follows, "at \(top), end \(end), of which \(growth) are new")
        #expect(controller.viewportTop == (follows && growth > 0 ? controller.endTop(viewport) : top))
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
