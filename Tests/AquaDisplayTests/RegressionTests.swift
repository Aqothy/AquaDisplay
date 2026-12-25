import CoreGraphics
import Foundation
import QuartzCore
import Synchronization
import Testing

@testable import AquaDisplay

/// Each test reproduces a bug that once reached apps, through the same calls an app or host makes.
/// Tests that need a background result at an exact moment place it where the layout queue delivers
/// it (the inbox, or the results held while backfill is paused) instead of racing the queue.
@MainActor
final class RegressionTests {
    private static let viewport = DisplayViewport(size: CGSize(width: 400, height: 300))
    /// Controllers hold their host weakly.
    private let host = FakeDisplayHost(viewport: viewport)

    private func makeController(laysOutItems: Bool = true) -> DisplayController {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: ListLayout(horizontalPadding: 0), laysOutItems: laysOutItems,
                // More workers than any test holds at a gate, so the first screen still prepares.
                concurrency: 4, scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
        controller.attach(host)
        return controller
    }

    private func store(_ controller: DisplayController, height: CGFloat, forItemAt index: Int) {
        let key = controller.currentKey(forItemAt: index)
        controller.storePreparedItem(
            PreparedEntry(
                itemID: controller.items[index].id, key: key,
                content: EmptyPreparedItem(width: key.width, height: height)))
    }

    private func select(_ controller: DisplayController, _ id: String, _ range: Range<Int>) {
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: id, offset: range.lowerBound),
                focus: TextPosition(itemID: id, offset: range.upperBound)))
    }

    /// Waits for the first reveal, then ticks frames until the list is quiet, as a host does after
    /// the app stops changing it. Until then the list pauses backfill on its own, which would hide
    /// the selection's pause.
    private func settle(_ controller: DisplayController) async {
        #expect(await eventually { !controller.isAwaitingInitialAlignment })
        for _ in 0...DisplayController.quietFramesToResume where controller.activity != .idle {
            controller.frameDidTick()
        }
        #expect(controller.activity == .idle)
    }

    // MARK: - Content versions

    /// An ID removed and added again before the next placement used to come back with the content
    /// version, and so the layout key, of its old content: the still-mounted layer kept its bitmap.
    @Test func reAddedIDRedrawsItsMountedLayer() {
        let controller = makeController(laysOutItems: false)
        let mounter = DisplayItemMounter(container: CALayer())
        let appearance = DisplayAppearance.testAppearance
        func show(_ text: String, height: CGFloat) {
            controller.setItems([TestTextItem(id: "x", text: text)])
            store(controller, height: height, forItemAt: 0)
            controller.setSizes(["x": CGSize(width: 400, height: height)])
            mounter.invalidate()
            mounter.place(
                controller, visible: CGRect(origin: .zero, size: Self.viewport.size), documentWidth: 400,
                appearance: appearance, scale: 2, showsContent: true)
        }
        show("old", height: 40)
        controller.setItems([])
        show("new", height: 80)
        let layer = mounter.container.sublayers?.lazy.compactMap { $0 as? DisplayItemLayer }
            .first { $0.itemID == "x" }
        #expect(layer?.content.size.height == 80)
    }

    /// The same reuse while the old content's prepare was running: the new item's job matched the
    /// running one and was dropped, and the old result was cached as current.
    @Test func reAddedIDDuringItsPrepareCachesTheNewContent() async {
        let controller = makeController()
        let gate = Gate()
        controller.setItems([GatedItem(id: "x", height: 40, gate: gate)])
        #expect(await eventually { gate.runs == 1 })
        controller.setItems([])
        controller.setItems([GatedItem(id: "x", height: 80)])
        gate.open()
        #expect(await eventually { controller.preparedEntry(forItemID: "x")?.size.height == 80 })
        #expect(controller.layout.size(at: 0).height == 80)
    }

    // MARK: - Held background results

    /// Removing the selected text unpauses backfill. Results held during the pause used to be
    /// applied right there, inside the edit, whose nested batch announced the change a second time.
    @Test(arguments: ["updateItems", "replaceItems", "setItems"])
    func removingSelectedTextAnnouncesTheChangeOnce(path: String) async {
        let controller = makeController()
        controller.setItems([TestTextItem(id: "a", text: "hello world"), TestTextItem(id: "z", text: "far")])
        select(controller, "a", 0..<5)
        await settle(controller)
        let held = PreparedEntry(
            itemID: "z", key: controller.currentKey(forItemAt: 1),
            content: EmptyPreparedItem(width: 400, height: 30))
        controller.deferredBackfillResults = [.prepared(held)]
        let (willChange, didChange) = (host.selectedTextWillChangeCount, host.selectedTextDidChangeCount)

        switch path {
        case "updateItems": controller.updateItems([(0, TestTextItem(id: "a", text: "other"))])
        case "replaceItems": controller.replaceItems(0..<1, with: [])
        default: controller.setItems([TestTextItem(id: "z", text: "far")])
        }

        #expect(controller.selection == nil)
        #expect(host.selectedTextWillChangeCount - willChange == 1)
        #expect(host.selectedTextDidChangeCount - didChange == 1)
        // The held result still lands, just not inside the edit.
        #expect(await eventually { controller.deferredBackfillResults.isEmpty })
        #expect(controller.layout.size(at: controller.index(forItemID: "z") ?? 0).height == 30)
    }

    /// Expansions land as splices from the last run up. One that cleared the selection used to apply
    /// held results on the spot, and a held expansion above shifted the runs still to be spliced:
    /// the next splice replaced items the app never removed.
    @Test func expansionClearingTheSelectionSplicesTheRightItems() async {
        // The queue's own expansions wait here, so only the results placed below land.
        let controller = makeController()
        let gate = Gate()
        defer { gate.open() }
        let low = HeldPlaceholder(id: "low", source: "low", rendered: ["a", "b", "c"], gate: gate)
        let mid = HeldPlaceholder(id: "mid", source: "mid", rendered: ["d", "e"], gate: gate)
        // The expansion keeps none of the source text selected below.
        let high = HeldPlaceholder(id: "high", source: "hello world", rendered: ["world"], gate: gate)
        let top = TestTextItem(id: "top", text: String(repeating: "first screen ", count: 200))
        let fillers = (0..<4).map { TestTextItem(id: "f\($0)", text: "filler") }
        let gap = (0..<2).map { TestTextItem(id: "g\($0)", text: "gap") }
        controller.setItems([top, low] + fillers + [mid] + gap + [high])
        await settle(controller)
        select(controller, "high", 0..<5)
        await settle(controller)

        controller.deferredBackfillResults = [expansion(of: low, in: controller)]
        let results = [expansion(of: mid, in: controller), expansion(of: high, in: controller)]
        controller.layoutInbox.state.withLock { $0.items = results.map { ($0, false) } }
        controller.drainInbox()
        #expect(await eventually { controller.deferredBackfillResults.isEmpty })

        let expected =
            ["top", "low#0", "low#1", "low#2"] + fillers.map(\.id) + ["mid#0", "mid#1"] + gap.map(\.id)
            + ["high#0"]
        #expect(controller.items.map(\.id) == expected)
    }

    private func expansion(of source: HeldPlaceholder, in controller: DisplayController) -> LayoutQueue.Result {
        let index = controller.index(forItemID: source.id) ?? 0
        return .expanded(
            LayoutQueue.Expansion(
                source: source, sourceVersion: controller.itemVersions[index], items: source.children, prepared: [],
                constraint: controller.currentKey(forItemAt: index).constraint,
                themeVersion: controller.appearance.themeVersion))
    }

    /// The app may change the list when it is told of an expansion, also while sizes of other rows arrived
    /// with it. It is told once, also when scrolling asked for the expansion twice.
    @Test(arguments: [0..<0, 1..<2, 6..<9])
    func expansionCallbacksCanChangeTheList(removed: Range<Int>) async {
        let controller = makeController()
        let gate = Gate()
        defer { gate.open() }
        let placeholder = HeldPlaceholder(id: "p", source: "p", rendered: ["a", "b"], gate: gate)
        let rows = (0..<9).map { GatedItem(id: "r\($0)", height: 100) }
        controller.setItems(rows)
        controller.replaceItems(5..<5, with: [placeholder])
        await settle(controller)
        var told: [String] = []
        controller.onExpanded = { source, _ in
            told.append(source.id)
            controller.replaceItems(removed, with: removed.isEmpty ? [GatedItem(id: "header", height: 77)] : [])
        }
        let last = controller.items.count - 1
        let entry = PreparedEntry(
            itemID: "r8", key: controller.currentKey(forItemAt: last), content: EmptyPreparedItem(width: 400, height: 170))
        let results = [.prepared(entry), expansion(of: placeholder, in: controller), expansion(of: placeholder, in: controller)]
        controller.layoutInbox.state.withLock { $0.items = results.map { ($0, false) } }
        controller.drainInbox()
        #expect(told == ["p"] && controller.index(forItemID: "p#1") != nil)
        for (index, item) in controller.items.enumerated() where item is GatedItem {
            let height: CGFloat = item.id == "r8" ? 170 : item.id == "header" ? 77 : 100
            #expect(controller.layout.size(at: index).height == height, "\(item.id)")
        }
    }

    /// Items prepared for the theme and width from before the app was told of them are prepared again.
    @Test(arguments: [false, true])
    func expandedItemsFitWhatACallbackChanges(isTheme: Bool) async {
        struct Row: DisplayItem, Equatable {
            let id: String
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 50)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem {
                EmptyPreparedItem(width: constraint.width, height: constraint.width + CGFloat(context.appearance.themeVersion))
            }
        }
        struct Placeholder: ExpandableDisplayItem, Equatable {
            let id: String
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 50)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem { EmptyPreparedItem(width: constraint.width, height: 50) }
            func expand(context: DisplayContext) -> [any DisplayItem] { [Row(id: "row")] }
        }
        let controller = makeController()
        controller.onExpanded = { [host] _, _ in
            if isTheme { return controller.setTheme(nil, version: 7) }
            host.viewport?.size.width = 300
            controller.viewportDidChange()
        }
        controller.setItems([Placeholder(id: "p")])
        #expect(await eventually {
            controller.frameDidTick()
            return controller.preparedEntry(forItemID: "row") != nil
        })
        await settle(controller)
        #expect(controller.layout.size(at: 0).height == (isTheme ? 407 : 300))
    }

    /// A placeholder can say it is shorter than the text it shows. The selected text stays selected in it.
    @Test func aSelectionStaysInAShortPlaceholder() async {
        let controller = makeController()
        let text = "one two three four five six seven eight"
        controller.setItems([TestTextItem(id: "a", text: text), TestTextItem(id: "b", text: "next")])
        select(controller, "a", 20..<30)
        controller.replaceItems(
            0..<1, with: [LazyPlaceholderItem(id: "p", groupID: "p", sourceText: "short", expandedParts: [text + " nine"])])
        #expect(controller.checkInvariants().isEmpty && controller.selectedText() == "ive six se")
        // Its text goes on past the length it says, for steps of the caret and a longer selection too.
        let (start, end) = (TextPosition(itemID: "p", offset: 20), TextPosition(itemID: "p", offset: 30))
        let next = TextPosition(itemID: "b", offset: 3)
        #expect(controller.position(from: end, offset: -1) == TextPosition(itemID: "p", offset: 29))
        #expect(controller.position(from: end, offset: 0) == end)
        #expect(controller.offset(from: start, to: next) == 4 && controller.position(from: start, offset: 4) == next)
        controller.setSelection(DisplaySelection(anchor: start, focus: next))
        #expect(controller.selectedText() == "ive six seven eight nine\nnex")
        // An offset past all of it is its end.
        controller.setSelection(DisplaySelection(anchor: start, focus: TextPosition(itemID: "p", offset: .max)))
        #expect(controller.selection?.focus.offset == text.utf16.count + 5)
        #expect(controller.position(from: TextPosition(itemID: "p", offset: .max), offset: 1)?.itemID == "b")
        controller.setSelection(DisplaySelection(anchor: start, focus: end))
        #expect(await eventually { controller.index(forItemID: "p") == nil })
        #expect(controller.checkInvariants().isEmpty && controller.selectedText() == "ive six se")
    }

    // MARK: - Sizes of prepared entries

    /// Sizes measured before are kept for the app to save when the width returns, as after two rotations.
    @Test func measuredSizesReturnWithTheWidth() async {
        let controller = makeController()
        controller.setItems((0..<40).map { GatedItem(id: "\($0)") })
        await settle(controller)
        #expect(await eventually { controller.backfill == .idle })
        let measured = controller.snapshotMeasuredSizes()?.itemSizes
        for width in [380, 400] as [CGFloat] {
            host.viewport?.size.width = width
            controller.viewportDidChange()
        }
        await settle(controller)
        #expect(await eventually { controller.backfill == .idle })
        #expect(controller.snapshotMeasuredSizes()?.itemSizes == measured)
    }

    /// `setLayout` estimates every item it can't reuse a size for, and used to keep their entries.
    /// When a later width made an entry current again, nothing replaced the item's estimate.
    @Test func layoutChangeKeepsNoEntryWhoseSizeItDropped() {
        let controller = makeController(laysOutItems: false)
        let items = (0..<3).map { TestTextItem(id: "r\($0)", text: "row \($0)") }
        controller.setItems(items)
        for index in items.indices { store(controller, height: 50 + CGFloat(index), forItemAt: index) }
        let constraint = controller.currentKey(forItemAt: 0).constraint

        controller.setLayout(ListLayout(horizontalPadding: 20))
        host.viewport = DisplayViewport(size: CGSize(width: 440, height: 300))
        controller.viewportDidChange()

        #expect(controller.currentKey(forItemAt: 0).constraint == constraint)
        for index in items.indices {
            guard let entry = controller.preparedEntry(forItemID: items[index].id),
                entry.key == controller.currentKey(forItemAt: index)
            else { continue }
            #expect(controller.layout.size(at: index) == entry.size)
        }
    }

    /// An entry stored for the current content must size its item, also inside a batch, where no
    /// prepare job follows the splice to hide that it didn't.
    @Test func storedEntrySizesItsItemInsideABatch() {
        let controller = makeController()
        controller.setItems([TestTextItem(id: "a", text: "a")])
        controller.updating {
            controller.replaceItems(1..<1, with: [TestTextItem(id: "b", text: "b")])
            store(controller, height: 123, forItemAt: 1)
        }
        #expect(controller.layout.size(at: 1).height == 123)
    }

    /// An entry for content the item no longer has must not mark it measured: backfill skips
    /// measured items, so it would never be sized.
    @Test func storedEntryForOldContentLeavesTheItemToBackfill() {
        let controller = makeController(laysOutItems: false)
        controller.setItems([TestTextItem(id: "a", text: "old")])
        let oldKey = controller.currentKey(forItemAt: 0)
        controller.updateItems([(0, TestTextItem(id: "a", text: "new"))])
        controller.storePreparedItem(
            PreparedEntry(itemID: "a", key: oldKey, content: EmptyPreparedItem(width: 400, height: 99)))
        #expect(controller.measuredItemSizes["a"] == nil)
        #expect(controller.layout.size(at: 0).height != 99)
    }

    /// Storing a stale entry must not overwrite an already-current cached entry, and storing a
    /// current entry whose height matches the estimate must still request placement to draw it.
    @Test func storedEntryKeepsCurrentCacheAndPlacesSameHeightUpdates() {
        let controller = makeController(laysOutItems: false)
        controller.setItems([TestTextItem(id: "a", text: "old")])
        let oldKey = controller.currentKey(forItemAt: 0)
        controller.updateItems([(0, TestTextItem(id: "a", text: "new"))])
        let existingHeight = controller.layout.size(at: 0).height
        let placementsBefore = host.placementRequests
        store(controller, height: existingHeight, forItemAt: 0)
        #expect(host.placementRequests > placementsBefore)

        let currentKey = controller.currentKey(forItemAt: 0)
        controller.storePreparedItem(
            PreparedEntry(itemID: "a", key: oldKey, content: EmptyPreparedItem(width: 400, height: 99)))
        #expect(controller.preparedEntry(forItemID: "a")?.key == currentKey)

        // Storing an entry for an item that was removed must not leave an orphan in the cache.
        controller.setItems([])
        controller.storePreparedItem(
            PreparedEntry(itemID: "a", key: currentKey, content: EmptyPreparedItem(width: 400, height: 99)))
        #expect(controller.preparedCount == 0)
        #expect(controller.preparedEntry(forItemID: "a") == nil)
    }

    @Test func paragraphRangeExcludesCRLFAndParagraphSeparators() throws {
        let controller = makeController(laysOutItems: false)
        controller.setItems([TestTextItem(id: "a", text: "First\r\nSecond\u{2029}Third\rFourth")])
        let first = try #require(controller.paragraphRange(around: TextPosition(itemID: "a", offset: 2)))
        #expect(controller.text(from: first.anchor, to: first.focus) == "First")
        let second = try #require(controller.paragraphRange(around: TextPosition(itemID: "a", offset: 9)))
        #expect(controller.text(from: second.anchor, to: second.focus) == "Second")
        let third = try #require(controller.paragraphRange(around: TextPosition(itemID: "a", offset: 16)))
        #expect(controller.text(from: third.anchor, to: third.focus) == "Third")
    }

    @Test func staleOffscreenEntryIsExcludedFromReadySpanAndPrefetched() {
        let controller = makeController()
        controller.setItems([
            TestTextItem(id: "vis", text: "Visible"),
            TestTextItem(id: "below", text: "Old text"),
        ])
        store(controller, height: 320, forItemAt: 0)
        store(controller, height: 100, forItemAt: 1)

        // Updating `below` with a known size leaves its old entry in `preparedCache` with a stale key.
        controller.updateItems(
            [(1, TestTextItem(id: "below", text: "New text"))],
            sizes: ["below": CGSize(width: controller.itemWidth, height: 100)])

        let mounter = DisplayItemMounter(container: CALayer())
        let visible = CGRect(x: 0, y: 0, width: 400, height: 300)
        mounter.place(
            controller, visible: visible, documentWidth: 400, appearance: .testAppearance, scale: 2,
            showsContent: true)

        // Scrolling < 1/8 screen (25 pt) reveals `below` at y = 320; readySpan must trigger placement.
        #expect(mounter.needsPlacement(visible: CGRect(x: 0, y: 25, width: 400, height: 300)))
    }

    @Test func setItemsAndReplaceItemsPreserveCollapsedCaretSelection() {
        let controller = makeController(laysOutItems: false)
        let a = TestTextItem(id: "a", text: "Alpha")
        let b = TestTextItem(id: "b", text: "Beta")
        controller.setItems([a, b])
        let caret = DisplaySelection(caret: TextPosition(itemID: "a", offset: 2))
        controller.setSelection(caret)

        controller.replaceItems(2..<2, with: [TestTextItem(id: "c", text: "Gamma")])
        #expect(controller.selection == caret)

        controller.setItems([a, b, TestTextItem(id: "c", text: "Gamma"), TestTextItem(id: "d", text: "Delta")])
        #expect(controller.selection == caret)
    }

    @Test func readingPlaceFallsBackToExpandedGroupWhenCustomGroupsBegin() {
        let controller = makeController(laysOutItems: false)
        let p0 = TestTextItem(id: "p0", text: "Placeholder")
        let a1 = TestTextItem(id: "a1", text: "Anchor")
        controller.setItems([p0, a1])
        controller.setSizes(["p0": CGSize(width: 400, height: 100), "a1": CGSize(width: 400, height: 100)])
        let hadCustomBefore = controller.itemIndex.hasCustomGroups
        #expect(!hadCustomBefore)

        let place = controller.readingPlace(atViewportTop: 120)
        #expect(place != nil)
        // Remove anchor `a1` and expand `p0` into grouped children sharing `groupID: "p0"`.
        controller.replaceItems(
            0..<2,
            with: [
                TestTextItem(id: "c0", text: "Child 0", groupID: "p0"),
                TestTextItem(id: "c1", text: "Child 1", groupID: "p0"),
            ],
            sizes: ["c0": CGSize(width: 400, height: 70), "c1": CGSize(width: 400, height: 80)])
        let hasCustomAfter = controller.itemIndex.hasCustomGroups
        #expect(hasCustomAfter)
        #expect(place.flatMap { controller.offset(for: $0) } == 150)
    }

    @Test func widthResizeAtTopOfInsetWaterfallKeepsTopInsetVisible() {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: WaterfallLayout(columns: .fixed(2), insets: DisplayEdgeInsets(all: 12)),
                laysOutItems: false,
                scrollBehavior: .default))
        let localHost = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        controller.setItems((0..<10).map { TestTextItem(id: "w\($0)", text: "Card \($0)") })
        controller.attach(localHost)
        #expect(localHost.viewportTop == 0)

        localHost.viewport = DisplayViewport(size: CGSize(width: 520, height: 300))
        controller.viewportDidChange()
        #expect(localHost.viewportTop == 0)
    }

    // MARK: - Placement

    /// Mounted layers outside the drawn rect used to be only moved, keeping the size they were
    /// drawn at. Widening shortens every message, so one just above the viewport, re-prepared
    /// there, hung its old text over the messages after it.
    @Test func widthChangeLeavesNoLayerLongerThanItsItem() async {
        let controller = makeController()
        controller.setItems((0..<6).map { WrappingItem(id: "m\($0)") })
        for index in 0..<6 { store(controller, height: 600, forItemAt: index) }
        await settle(controller)
        let mounter = DisplayItemMounter(container: CALayer())
        func place() {
            let size = host.viewport?.size ?? .zero
            mounter.invalidate()
            mounter.place(
                controller, visible: CGRect(origin: CGPoint(x: 0, y: host.viewportTop), size: size),
                documentWidth: size.width, appearance: .testAppearance, scale: 2, showsContent: true)
        }
        for top: CGFloat in [900, 1500] {
            host.setViewportTop(top)
            controller.viewportDidChange()
            place()
        }

        // With frame ticks, as in the apps, a width change draws only the visible rect.
        host.deliversFrameTicks = true
        host.viewport = DisplayViewport(size: CGSize(width: 800, height: 300))
        controller.viewportDidChange()
        // Urgent work finishes for the messages above the viewport, outside the drawn rect.
        for index in 0..<2 { store(controller, height: 300, forItemAt: index) }
        place()

        let layers = mounter.container.sublayers?.compactMap { $0 as? DisplayItemLayer } ?? []
        for layer in layers {
            guard let index = layer.itemID.flatMap({ controller.itemIndex.index(for: $0) }) else { continue }
            #expect(layer.frame.height == controller.layout.frame(forItemAt: index).height, "\(layer.itemID ?? "")")
        }
        let frames = layers.map(\.frame).sorted { $0.minY < $1.minY }
        for (upper, lower) in zip(frames, frames.dropFirst()) { #expect(upper.maxY <= lower.minY) }
    }

    // MARK: - Theme

    @Test func setThemeNilClearsTheTheme() {
        let controller = DisplayController()
        controller.setTheme("theme", version: 1)
        controller.setTheme(nil, version: 2)
        #expect(controller.context.theme(as: String.self) == nil)
        #expect(controller.appearance.themeVersion == 2)
    }

    /// Content that isn't ready in a second is shown anyway.
    @Test func aBlockedListIsShownAfterTheTimeout() async {
        let controller = DisplayController()
        controller.isInitialAlignmentBlocked = { _ in true }
        controller.setItems([GatedItem(id: "a")])
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        controller.attach(host)
        #expect(!host.isContentVisible)
        #expect(await eventually(within: .seconds(60)) { host.isContentVisible })
    }

    // MARK: - Layout queue

    /// Items that wait when their view goes away are not prepared for it.
    @Test func aDetachDropsTheWorkThatWaits() async {
        let controller = DisplayController(configuration: DisplayConfiguration(concurrency: 1))
        let gate = Gate()
        controller.setItems((0..<5).map { GatedItem(id: "\($0)", gate: gate) })
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        controller.attach(host)
        #expect(await eventually { gate.runs == 1 })
        controller.detach(host)
        await controller.queue.drainMailbox()
        gate.open()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(gate.runs == 1)
    }

    /// Each urgent generation starts with the controller's scheduled work, and prefetches add to it.
    @Test func workOfOneGenerationAddsUp() async {
        let delivered = Mutex<Set<String>>([])
        let queue = LayoutQueue(concurrency: 1) { result, _, _, _ in
            if case .prepared(let entry) = result { delivered.withLock { _ = $0.insert(entry.itemID) } }
        }
        let gate = Gate()
        queue.enqueueUrgent([Self.job(GatedItem(id: "held", gate: gate))], generation: 1)
        #expect(await eventually { gate.runs == 1 })
        queue.enqueueUrgent([Self.job(GatedItem(id: "prefetched"))], generation: 2)
        queue.enqueueUrgent([Self.job(GatedItem(id: "scheduled"))], generation: 2)
        await queue.drainMailbox()
        gate.open()
        #expect(await eventually { delivered.withLock { $0 } == ["held", "prefetched", "scheduled"] })
    }

    private static func job(_ item: GatedItem, priority: Int = 0) -> LayoutQueue.Job {
        let key = LayoutKey(contentVersion: 1, width: 400, themeVersion: 0)
        let request = LayoutQueue.PrepareRequest(item: item, key: key, context: DisplayContext(), previous: nil)
        return LayoutQueue.Job(id: item.id, work: .prepare(request), priority: priority)
    }

    // MARK: - End-jump scheduling and zero-width recovery

    @Test func jumpToEndSchedulesDestinationWorkPlacementAndClearsFrameUpdatesOnNilViewport() async {
        let controller = makeController()
        let items = (0..<80).map { GatedItem(id: "i\($0)", height: 40) }
        controller.setItems(items)
        await settle(controller)
        #expect(await eventually { controller.backfill == .idle })

        // Non-animated jump from top to bottom must place items and prepare the destination band.
        let beforePlacement = host.placementRequests
        controller.jumpToEnd(animated: false)
        #expect(host.placementRequests > beforePlacement)
        #expect(await eventually { controller.preparedEntry(forItemID: "i79") != nil })

        // Animated jump stepped by frameDidTick must place items and stop frame updates if viewport vanishes.
        host.animatesJumps = true
        host.deliversFrameTicks = true
        host.simulateReaderScroll(to: 0, controller: controller)
        controller.jumpToEnd(animated: true)
        #expect(controller.jump != nil)
        #expect(host.needsFrameUpdates)
        let placementsBeforeTick = host.placementRequests
        controller.frameDidTick()
        #expect(host.placementRequests > placementsBeforeTick)

        host.viewport = nil
        controller.frameDidTick()
        #expect(controller.jump == nil)
        // Drain quiet frames so activity returns to idle and frame updates turn off.
        for _ in 0..<DisplayController.quietFramesToResume { controller.frameDidTick() }
        #expect(!host.needsFrameUpdates)
    }

    /// A jump before the first screen is ready replaces the place it was to open at.
    @Test func aJumpBeforeTheRevealOpensAtTheEnd() async {
        let controller = makeController()
        controller.setItems((0..<40).map { GatedItem(id: "\($0)") })
        controller.restoreSavedPlace(DisplaySavedPlace(anchorID: "20", offsetIntoItem: 0, groupID: "20", offsetIntoGroup: 0))
        controller.jumpToEnd(animated: false)
        #expect(controller.reveal?.pendingRestore == nil)
    }

    /// The end keeps moving while a reply streams in. A jump there must arrive, and stay.
    @Test func aJumpToTheEndFollowsIt() async {
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: ScrollBehavior(anchorEdge: .bottom, pinsToEnd: true)))
        controller.setItems((0..<40).map { GatedItem(id: "\($0)") })
        controller.attach(host)
        #expect(await eventually { host.isContentVisible })
        host.simulateReaderScroll(to: 200, controller: controller)
        #expect(!controller.isFollowing)
        controller.jumpToEnd(animated: false)
        #expect(controller.isFollowing)
        controller.setItems((0..<41).map { GatedItem(id: "\($0)") })
        #expect(host.viewportTop == 1_340)
    }

    /// It goes one way, and arrives, unless the reader scrolls. A fold or leaving the window doesn't stop it halfway.
    @Test func anAnimatedJumpArrives() async {
        let controller = makeController()
        host.animatesJumps = true
        controller.setItems((0..<400).map { GatedItem(id: "\($0)", height: 60) })
        await settle(controller)
        func start() {
            host.simulateReaderScroll(to: 1_000, controller: controller)
            controller.jumpToEnd(animated: true)
            #expect(controller.jump != nil && host.viewportTop == 1_000)
        }
        start()
        var tops = [host.viewportTop]
        // Without letting other tests in between, which could take all of its time.
        while controller.jump != nil, tops.count < 10_000 {
            usleep(1_000)
            controller.frameDidTick()
            tops.append(host.viewportTop)
        }
        let end = controller.layout.totalHeight - 300
        #expect(tops.count > 3 && tops == tops.sorted() && tops.last == end)

        start()
        host.simulateReaderScroll(to: 2_000, controller: controller)
        controller.frameDidTick()
        #expect(controller.jump == nil && host.viewportTop == 2_000)

        start()
        controller.frameDidTick()
        let viewport = host.viewport
        host.viewport = nil
        controller.viewportDidChange()
        #expect(controller.jump == nil)
        host.viewport = viewport
        controller.viewportDidChange()
        #expect(host.viewportTop == end)

        start()
        controller.frameDidTick()
        controller.detach(host)
        #expect(controller.savedPlace().flatMap(controller.offset(for:)) == end)
        controller.attach(host)
        #expect(host.viewportTop == end)
    }

    /// It arrives at a row that isn't expanded yet too, also when the view is folded meanwhile.
    @Test(arguments: [false, true], [100, 300])
    func aJumpArrivesAtAnUnexpandedRow(isFolded: Bool, index: Int) async {
        let controller = makeController()
        controller.setItems(
            (0..<400).map { i -> any DisplayItem in
                i == index
                    ? LazyPlaceholderItem(id: "p", groupID: "g", sourceText: "a b", expandedParts: ["a", "b"], estimated: 60)
                    : GatedItem(id: "\(i)", height: 60)
            })
        await settle(controller)
        host.simulateReaderScroll(to: 12_000, controller: controller)
        let viewport = host.viewport
        if isFolded {
            host.viewport = nil
            controller.viewportDidChange()
        }
        controller.scrollToItem("p")
        host.viewport = viewport
        controller.viewportDidChange()
        await settle(controller)
        #expect(await eventually { controller.items.count == 401 })
        #expect(host.viewportTop == controller.layout.frame(forItemAt: index).minY)
    }

    /// A jump that a fold cuts short, or that comes while the view is folded, arrives when it opens again.
    @Test(arguments: [false, true])
    func aJumpArrivesWhenTheViewUnfolds(jumpsFirst: Bool) async {
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: ScrollBehavior(anchorEdge: .bottom, pinsToEnd: true)))
        controller.setItems((0..<40).map { GatedItem(id: "\($0)") })
        controller.attach(host)
        #expect(await eventually { host.isContentVisible })
        host.simulateReaderScroll(to: 200, controller: controller)
        host.animatesJumps = true
        let viewport = host.viewport
        if jumpsFirst { controller.jumpToEnd(animated: true) }
        host.viewport = nil
        controller.viewportDidChange()
        if !jumpsFirst { controller.jumpToEnd(animated: true) }
        #expect(controller.jump == nil)
        host.viewport = viewport
        controller.viewportDidChange()
        #expect(host.viewportTop == 1_300)
    }

    /// Without pinning too, a jump before the reveal or while folded is kept.
    @Test(arguments: [false, true])
    func aJumpNeedsNoPinning(isRevealed: Bool) async {
        let controller = makeController()
        controller.setItems((0..<40).map { GatedItem(id: "\($0)") })
        if isRevealed {
            await settle(controller)
            host.viewport = nil
            controller.viewportDidChange()
        }
        controller.jumpToEnd(animated: false)
        #expect(!isRevealed || controller.savedPlace()?.anchorID == "39")
        host.viewport = Self.viewport
        controller.viewportDidChange()
        await settle(controller)
        #expect(host.viewportTop == 1_300)
    }

    /// Frames that a live scroll asked for stop with it, unless results wait to be shown.
    @Test func framesStopWhenALiveScrollEnds() async {
        let controller = makeController()
        controller.setItems((0..<40).map { GatedItem(id: "\($0)") })
        await settle(controller)
        host.deliversFrameTicks = true
        host.isLiveScrolling = true
        host.simulateReaderScroll(to: 50, controller: controller)
        #expect(host.needsFrameUpdates)
        host.isLiveScrolling = false
        controller.liveScrollDidEnd()
        #expect(host.needsFrameUpdates == controller.desiredFrameUpdates)
    }

    /// SwiftUI attaches a view's replacement before it detaches the view.
    @Test func aReplacementTakesOverThePlace() async {
        let controller = makeController()
        controller.setItems((0..<40).map { GatedItem(id: "\($0)") })
        await settle(controller)
        host.deliversFrameTicks = true
        host.simulateReaderScroll(to: 210, controller: controller)
        #expect(host.needsFrameUpdates)
        let replacement = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        controller.attach(replacement)
        controller.detach(host)
        #expect(controller.host === replacement && replacement.viewportTop == 210)
        #expect(!host.needsFrameUpdates)
    }

    @Test func wideningFromZeroItemWidthAfterRevealInvalidatesStaleSizes() async {
        let paddedHost = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 350)))
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: ListLayout(horizontalPadding: 20), laysOutItems: true, concurrency: 4,
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
        controller.attach(paddedHost)
        let items = (0..<40).map { WrappingItem(id: "w\($0)") }
        controller.setItems(items)
        #expect(await eventually { !controller.isAwaitingInitialAlignment })
        #expect(await eventually { controller.backfill == .idle })
        let initialWidth = controller.itemWidth
        #expect(initialWidth == 360)

        // Narrow below horizontalPadding * 2 so itemWidth becomes 0, then widen to a different width.
        paddedHost.viewport = DisplayViewport(size: CGSize(width: 30, height: 350))
        controller.viewportDidChange()
        #expect(controller.itemWidth == 0)

        paddedHost.viewport = DisplayViewport(size: CGSize(width: 240, height: 350))
        controller.viewportDidChange()
        #expect(controller.itemWidth == 200)
        // Visible item w0 (0..<1200) is re-prepared immediately, and offscreen keptBand item w1 (1200..<2400) via backfill.
        #expect(controller.preparedEntry(forItemID: "w0")?.key.width == 200)
        #expect(await eventually { controller.preparedEntry(forItemID: "w1")?.key.width == 200 })
    }

    @Test func urgentCompletionDuringPausedBackfillStillCompletesBackfillOnResume() async {
        let controller = makeController()
        let items = (0..<20).map { TestTextItem(id: "b\($0)", text: "Row \($0)") }
        controller.setItems(items)
        await settle(controller)
        #expect(await eventually { controller.backfill == .idle })

        // Pause backfill with a selection while simulating an urgent completion that carries
        // `finishedBackfillGeneration` with empty deferred results.
        select(controller, "b0", 0..<3)
        controller.backfill = .running
        let gen = controller.backfillGeneration
        controller.layoutInbox.state.withLock { s in
            s.finishedBackfillGeneration = gen
        }
        controller.drainInbox()
        #expect(controller.backfill == .running)

        // Clearing selection unpauses backfill and must drain the stranded completion.
        controller.setSelection(nil)
        #expect(await eventually { controller.backfill == .idle })
    }

    @Test func readerScrollCancellingEndJumpClearsFrameUpdatesWithoutFrameTicks() async {
        let controller = makeController()
        host.animatesJumps = true
        host.deliversFrameTicks = false
        let items = (0..<60).map { GatedItem(id: "j\($0)", height: 40) }
        controller.setItems(items)
        await settle(controller)

        controller.jumpToEnd(animated: true)
        #expect(controller.jump != nil)
        #expect(host.needsFrameUpdates)

        // Non-live-scroll reader scroll cancels jump and must immediately turn off frame updates.
        host.simulateReaderScroll(to: 120, controller: controller)
        #expect(controller.jump == nil)
        #expect(!host.needsFrameUpdates)
    }

    @Test func preRevealAndNoLayoutMutationsNeverLeaveBackfillNeedsRebuild() {
        let preReveal = makeController()
        #expect(preReveal.isAwaitingInitialAlignment)
        preReveal.replaceItems(0..<0, with: [GatedItem(id: "p0", height: 40)])
        #expect(preReveal.backfill == .idle)
        preReveal.updateItems([(0, GatedItem(id: "p0", height: 60))])
        #expect(preReveal.backfill == .idle)
        preReveal.setItems([])
        #expect(preReveal.backfill == .idle)

        let noLayout = makeController(laysOutItems: false)
        noLayout.setItems([TestTextItem(id: "n0", text: "Hello")])
        noLayout.replaceItems(1..<1, with: [TestTextItem(id: "n1", text: "World")])
        noLayout.updateItems([(0, TestTextItem(id: "n0", text: "Updated"))])
        #expect(noLayout.backfill == .idle)
    }
}

/// A placeholder whose selection runs over its source text (`renderedSelectableText` is `nil`),
/// so expanding it clears a selection inside it. Expanding waits for `gate`.
private struct HeldPlaceholder: ExpandableDisplayItem, SelectableDisplayItem {
    let id: String
    let source: String
    let rendered: [String]
    let gate: Gate

    var children: [any DisplayItem] {
        rendered.enumerated().map { TestTextItem(id: "\(id)#\($0.offset)", text: $0.element, groupID: id) }
    }

    func isContentEqual(to other: any DisplayItem) -> Bool {
        guard let other = other as? Self else { return false }
        return other.id == id && other.source == source && other.rendered == rendered && other.gate === gate
    }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 40)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(width: constraint.width, height: 40)
    }

    func expand(context: DisplayContext) -> [any DisplayItem] {
        gate.pass()
        return children
    }

    func selectableUTF16Length(context: DisplayContext) -> Int? { source.utf16.count }
    func selectableText(context: DisplayContext) -> String? { source }
}

@MainActor
private func eventually(within timeout: Duration = .seconds(60), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return true
}

/// An item that gets shorter as it gets wider, as wrapped text does.
private struct WrappingItem: DisplayItem {
    let id: String

    func isContentEqual(to other: any DisplayItem) -> Bool { (other as? WrappingItem)?.id == id }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 240_000 / constraint.width)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(width: constraint.width, height: 240_000 / constraint.width)
    }
}
