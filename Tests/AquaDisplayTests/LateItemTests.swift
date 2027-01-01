import CoreGraphics
import Foundation
import IOSurface
import QuartzCore
import Testing

@testable import AquaDisplay

/// No frame of a scroll waits for an item that takes long, which shows what it did before until it is ready.
@MainActor
struct LateItemTests {
    /// 100 rows, scrolled to one that waits at `gate`.
    private func scrolled(to gate: Gate) async throws -> (DisplayController, FakeDisplayHost) {
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 400)))
        let controller = DisplayController()
        controller.longestWait = 0
        controller.setItems((0..<100).map { GatedItem(id: "\($0)", gate: $0 == 50 ? gate : Gate(isOpen: true)) })
        controller.attach(host)
        try await TestImageHelpers.waitUntil { host.isContentVisible }
        controller.waitsForAll = false
        host.isLiveScrolling = true
        host.simulateReaderScroll(to: 2_000, controller: controller)
        return (controller, host)
    }

    private func placeItems(_ controller: DisplayController, _ host: FakeDisplayHost) {
        controller.ensureVisibleItemsReady(in: CGRect(x: 0, y: host.viewportTop, width: 300, height: 400))
    }

    @Test func aScrollGoesOnWithoutASlowItem() async throws {
        let gate = Gate()
        let (controller, host) = try await scrolled(to: gate)
        for _ in 0..<3 { placeItems(controller, host) }
        #expect(controller.preparedEntry(forItemID: "50") == nil)
        try await TestImageHelpers.waitUntil { controller.preparedEntry(forItemID: "51") != nil }
        // The finger lifts, and the frame still doesn't wait.
        host.isLiveScrolling = false
        placeItems(controller, host)
        #expect(controller.preparedEntry(forItemID: "50") == nil)

        let requests = host.placementRequests
        gate.open()
        try await TestImageHelpers.waitUntil { controller.preparedEntry(forItemID: "50") != nil }
        #expect(gate.runs == 1)
        #expect(controller.lateLayouts.isEmpty && host.placementRequests > requests)
    }

    @Test func aScrollGoesOnWhileAMessageIsRead() async throws {
        struct Message: ExpandableDisplayItem {
            let id = "message", gate: Gate, rows: Gate
            func isContentEqual(to other: any DisplayItem) -> Bool { true }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 40)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem { EmptyPreparedItem(width: constraint.width, height: 40) }
            func expand(context: DisplayContext) -> [any DisplayItem] {
                gate.pass()
                return [GatedItem(id: "row 1", gate: rows), GatedItem(id: "row 2")]
            }
        }
        let (gate, rows) = (Gate(), Gate())
        let (controller, host) = try await scrolled(to: Gate(isOpen: true))
        controller.replaceItems(50..<51, with: [Message(gate: gate, rows: rows)])
        for _ in 0..<3 { placeItems(controller, host) }
        #expect(gate.runs <= 1 && controller.itemIndex.index(for: "message") != nil)
        try await TestImageHelpers.waitUntil { controller.preparedEntry(forItemID: "51") != nil }

        // A frame has waited for it, so none waits for its rows, as the next one may begin right now.
        (controller.longestWait, host.frameDuration) = (0.6, 100)
        gate.open()
        try await TestImageHelpers.waitUntil {
            placeItems(controller, host)
            return controller.preparedEntry(forItemID: "row 2") != nil
        }
        #expect(gate.runs == 1 && controller.itemIndex.index(for: "message") == nil)
        #expect(controller.preparedEntry(forItemID: "row 1") == nil)
        rows.open()
        try await TestImageHelpers.waitUntil { controller.preparedEntry(forItemID: "row 1") != nil }
    }

    /// Else the cores are busy with messages that the reader has passed when the next ones come into view.
    @Test func whatTheViewHasPassedIsNotLaidOut() async throws {
        let (gate, host) = (Gate(), FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 400))))
        let controller = DisplayController()
        controller.longestWait = 0
        let cores = ProcessInfo.processInfo.activeProcessorCount
        controller.setItems(
            (0..<1_000).map { GatedItem(id: "\($0)", height: 100 / CGFloat(cores), gate: $0 < 500 ? Gate(isOpen: true) : gate) })
        controller.attach(host)
        try await TestImageHelpers.waitUntil { host.isContentVisible && controller.isIdle }
        controller.waitsForAll = false
        host.simulateReaderScroll(to: controller.layout.frame(forItemAt: 600).minY, controller: controller)
        placeItems(controller, host)
        #expect(controller.lateLayouts.count >= 4 * cores)
        host.simulateReaderScroll(to: 0, controller: controller)
        let requests = host.placementRequests
        gate.open()
        try await TestImageHelpers.waitUntil { controller.isIdle }
        #expect(gate.runs <= 2 * cores && host.placementRequests - requests <= 2 * cores)
    }

    @Test func aScrollGoesOnWhileABandIsDrawn() async throws {
        struct Drawing: DisplayItem {
            let id = "0", gate: Gate
            func isContentEqual(to other: any DisplayItem) -> Bool { true }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 1_000)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem { Prepared(size: estimatedSize(for: constraint, context: context), gate: gate) }
            struct Prepared: DisplayPreparedItem {
                let size: CGSize, gate: Gate
                func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) { gate.pass() }
            }
        }
        let (gate, host) = (Gate(), FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 400))))
        let (controller, container) = (DisplayController(), CALayer())
        let mounter = DisplayItemMounter(container: container)
        controller.setItems([Drawing(gate: gate)])
        controller.attach(host)
        try await TestImageHelpers.waitUntil { controller.isIdle }
        controller.waitsForAll = false
        controller.longestWait = 0
        host.simulateReaderScroll(to: 100, controller: controller)
        mounter.place(controller, for: host)
        let bands = (container.sublayers ?? []).flatMap { $0.sublayers ?? [] }.compactMap { $0 as? DisplayBandLayer }
        #expect(!bands.isEmpty && bands.allSatisfy { !$0.isCurrent })
        gate.open()
        try await TestImageHelpers.waitUntil { bands.allSatisfy(\.isCurrent) }
    }

    @Test func anItemThatChangesWhileItIsLateShowsWhatItIsNow() async throws {
        let gate = Gate()
        let (controller, host) = try await scrolled(to: gate)
        placeItems(controller, host)
        controller.updateItems([(50, GatedItem(id: "50", height: 90))])
        placeItems(controller, host)
        gate.open()
        try await TestImageHelpers.waitUntil {
            placeItems(controller, host)
            return controller.layout.size(at: 50).height == 90 && controller.lateLayouts.isEmpty
        }
        #expect(controller.preparedEntry(forItemID: "50")?.key == controller.currentKey(forItemAt: 50))
    }

    /// A row that is shown, and then takes long to lay out again.
    private func shown(_ gate: Gate) async throws -> (DisplayController, FakeDisplayHost) {
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 400)))
        let controller = DisplayController()
        controller.longestWait = 0
        controller.setItems([GatedItem(id: "0", gate: gate), GatedItem(id: "1")])
        controller.attach(host)
        try await TestImageHelpers.waitUntil { host.isContentVisible }
        controller.waitsForAll = false
        gate.close()
        return (controller, host)
    }

    /// There is nothing else to look at, so a blank view would only flash.
    @Test func aJumpWaitsForAllThatItShows() async throws {
        let (controller, host) = try await scrolled(to: Gate(isOpen: true))
        controller.scrollToItem("80")
        placeItems(controller, host)
        #expect((80..<90).allSatisfy { controller.preparedEntry(forItemID: "\($0)") != nil })
    }

    /// What the app adds is no reason for a late frame either.
    @Test func aNewItemThatTakesLongIsNotWaitedFor() async throws {
        let (gate, (controller, host)) = (Gate(), try await shown(Gate(isOpen: true)))
        controller.setItems([GatedItem(id: "new", gate: gate), GatedItem(id: "next")])
        placeItems(controller, host)
        #expect(controller.preparedEntry(forItemID: "new") == nil)
        gate.open()
        try await TestImageHelpers.waitUntil { controller.preparedEntry(forItemID: "new") != nil }
    }

    /// Dragging the window's edge doesn't wait, or lay out a long message for each width that has already passed.
    @Test func aResizeShowsTheOldLinesUntilTheNewOnesAreReady() async throws {
        let gate = Gate(isOpen: true)
        let (controller, host) = try await shown(gate)
        let (old, runs) = (try #require(controller.preparedEntry(forItemID: "0")), gate.runs)
        for width in stride(from: CGFloat(310), through: 400, by: 10) {
            host.viewport = DisplayViewport(size: CGSize(width: width, height: 400))
            controller.viewportDidChange()
            placeItems(controller, host)
            #expect(controller.preparedEntry(forItemID: "0")?.key == old.key)
            #expect(controller.layout.size(at: 0).height == 40)
        }
        try await TestImageHelpers.waitUntil { gate.runs == runs + 1 }
        gate.open()
        try await TestImageHelpers.waitUntil {
            placeItems(controller, host)
            return controller.isIdle
        }
        #expect(controller.preparedEntry(forItemID: "0")?.key == controller.currentKey(forItemAt: 0))
        #expect(gate.runs == runs + 2)
    }

    /// The bitmaps of the old lines stay in their place, neither drawn again nor stretched to the new width.
    @Test func theOldLinesLookTheSameWhileTheNewOnesAreLate() async throws {
        struct Lines: DisplayItem {
            let id = "0", gate: Gate
            var text: TextItem { TextItem(id: id, text: String(repeating: "Some words to wrap. ", count: 60)) }
            func isContentEqual(to other: any DisplayItem) -> Bool { true }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                text.estimatedSize(for: constraint, context: context)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem {
                gate.pass()
                return text.prepare(for: constraint, context: context, previous: previous)
            }
        }
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 400)))
        let (controller, gate, container) = (DisplayController(), Gate(isOpen: true), CALayer())
        let (mounter, appearance) = (DisplayItemMounter(container: container), DisplayAppearance.testAppearance)
        controller.longestWait = 0
        controller.setItems([Lines(gate: gate)])
        controller.attach(host)
        try await TestImageHelpers.waitUntil { controller.isIdle }
        controller.waitsForAll = false
        func shown(_ width: CGFloat) -> [String] {
            func tiles(_ layer: CALayer) -> [String] {
                let own = (layer.contents as? IOSurface).map {
                    "\(IOSurfaceGetID($0)) drawn \($0.seed) at \(layer.convert(layer.bounds, to: container))"
                }
                return (own.map { [$0] } ?? []) + (layer.sublayers ?? []).flatMap(tiles)
            }
            placeItems(controller, host)
            mounter.place(
                controller, visible: CGRect(x: 0, y: 0, width: width, height: 400), documentWidth: width,
                appearance: appearance, scale: 2, showsContent: true)
            return tiles(container)
        }
        var old: [String] = []
        try await TestImageHelpers.waitUntil {
            old = shown(300)
            return !old.isEmpty
        }
        gate.close()
        for width: CGFloat in [260, 340] {
            host.viewport = DisplayViewport(size: CGSize(width: width, height: 400))
            controller.viewportDidChange()
            #expect(shown(width) == old)
        }
        gate.open()
        try await TestImageHelpers.waitUntil { shown(340) != old && controller.isIdle }
    }

    /// A long message that grows faster than it can be laid out shows what is ready so far.
    @Test func aStreamShowsWhatIsReady() async throws {
        let gate = Gate(isOpen: true)
        let (controller, host) = try await shown(gate)
        for height in [50, 60, 70] {
            controller.updateItems([(0, GatedItem(id: "0", height: CGFloat(height), gate: gate))])
            placeItems(controller, host)
            #expect(controller.layout.size(at: 0).height == 40)
        }
        gate.open()
        var heights: [CGFloat] = [40]
        host.onDocumentHeightChange = { _ in heights.append(controller.layout.size(at: 0).height) }
        try await TestImageHelpers.waitUntil {
            placeItems(controller, host)
            return controller.isIdle
        }
        #expect(heights.removingRepeats() == [40, 50, 70])
    }

    @Test func aLateLayoutFromAnotherThemeOrReplacedByAPlaceholderIsDropped() async throws {
        let gate = Gate()
        let (controller, host) = try await scrolled(to: gate)
        placeItems(controller, host)
        // Replaced by a placeholder with the same ID while the old layout is still running.
        let placeholder = LazyPlaceholderItem(id: "50", groupID: "50", sourceText: "src", expandedParts: ["child"])
        controller.replaceItems(50..<51, with: [placeholder])
        gate.open()
        try await TestImageHelpers.waitUntil { controller.lateLayouts.isEmpty }
        #expect(controller.preparedEntry(forItemID: "50") == nil)

        // Theme version changed while an item is late: the stale theme's layout must not be cached.
        let themeGate = Gate()
        let (controller2, host2) = try await scrolled(to: themeGate)
        placeItems(controller2, host2)
        controller2.setTheme("t1", version: 1)
        themeGate.open()
        try await TestImageHelpers.waitUntil { controller2.lateLayouts.isEmpty }
        #expect(controller2.preparedEntry(forItemID: "50")?.key.themeVersion != 0)
    }
}

extension [CGFloat] {
    fileprivate func removingRepeats() -> [CGFloat] { reduce(into: []) { if $0.last != $1 { $0.append($1) } } }
}
