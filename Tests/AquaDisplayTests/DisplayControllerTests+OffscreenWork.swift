import CoreGraphics
import Foundation
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

/// Which items are prepared before they come into view, when, and what is kept of them.
extension DisplayControllerTests {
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
        await controller.queue.drainMailbox()
        #expect(controller.queue.isBackfillPaused)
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

    func frameTickingController(rows: Int, ticks: Bool = true) async throws -> (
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
    func runFrames(
        _ controller: DisplayController, _ host: FakeDisplayHost, until done: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !done(), ContinuousClock.now < deadline {
            if host.needsFrameUpdates { controller.frameDidTick() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Waits without ticking, as while the view keeps changing.
    func waitWithoutFrames(until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !done(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func placeholders(_ count: Int, estimated: CGFloat = 30) -> [any DisplayItem] {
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
}
