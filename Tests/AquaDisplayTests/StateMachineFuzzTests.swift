import CoreGraphics
import Foundation
import QuartzCore
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

/// Pure differential oracles for `AquaDisplay` algorithmic cores and a stateful, shrinkable
/// state-machine fuzzer for `DisplayController` + `DisplayItemMounter` + `LayoutQueue`.
///
/// Scales cleanly via `AQUADISPLAY_FUZZ_SCALE` (default `1` for fast pre-commit checks, `10` for
/// PR gates, `100+` for extended chaos runs).
@Suite struct DataStructureOracleTests {
    private static let scale: Int = max(
        1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)

    @Test(arguments: 0..<6)
    func itemIndexMatchesNaiveArrayModel(seed: UInt64) {
        var rng = TestRNG(seed: 0x1D30_0000 ^ seed)
        var index = ItemIndex()
        var modelIDs: [String] = []
        var modelGroups: [String] = []
        var modelSpans: [Int] = []
        let idPool = (0..<(seed.isMultiple(of: 2) ? 200 : 20)).map { "id\($0)" }
        let groupPool = (0..<(seed.isMultiple(of: 3) ? 6 : 40)).map { "g\($0)" }

        func randomRun(_ n: Int, customGroups: Bool) -> ([String], [String], [Int]) {
            var ids: [String] = []
            var groups: [String] = []
            var spans: [Int] = []
            var g = rng.pick(groupPool)
            for _ in 0..<n {
                let id = rng.pick(idPool)
                ids.append(id)
                if rng.chance(40) { g = rng.pick(groupPool) }
                groups.append(customGroups ? g : id)
                spans.append(rng.chance(20) ? 0 : 1 + rng.int(in: 0..<40))
            }
            return (ids, groups, spans)
        }

        for step in 0..<(150 * Self.scale) {
            let n = modelIDs.count
            switch rng.int(in: 0..<10) {
            case 0:
                let custom = rng.chance(50)
                let (ids, groups, spans) = randomRun(rng.int(in: 0..<30), customGroups: custom)
                index.replaceAll(ids: ids, groups: custom ? groups : nil, spans: spans)
                modelIDs = ids
                modelGroups = groups
                modelSpans = spans
            case 1 where n > 0:
                let k = rng.int(in: 0..<n)
                let span = rng.chance(20) ? 0 : 1 + rng.int(in: 0..<40)
                index.setSelectableSpan(span, at: k)
                modelSpans[k] = span
            default:
                let lo = rng.int(in: 0..<(n + 1))
                let hi = min(n, lo + rng.int(in: 0..<6))
                let (ids, groups, spans) = randomRun(rng.int(in: 0..<6), customGroups: rng.chance(60))
                index.replace(lo..<hi, ids: ids, groups: groups, spans: spans)
                modelIDs.replaceSubrange(lo..<hi, with: ids)
                modelGroups.replaceSubrange(lo..<hi, with: groups)
                modelSpans.replaceSubrange(lo..<hi, with: spans)
            }

            #expect(index.ids == modelIDs, "seed \(seed) step \(step)")
            for id in idPool {
                #expect(index.index(for: id) == modelIDs.firstIndex(of: id), "seed \(seed) step \(step) id \(id)")
            }
            for g in groupPool {
                #expect(
                    index.groupStart(for: g) == modelGroups.firstIndex(of: g),
                    "seed \(seed) step \(step) group \(g)")
            }
            let m = modelIDs.count
            for _ in 0..<3 {
                let a = rng.int(in: 0..<(m + 1))
                let b = rng.int(in: a..<(m + 1))
                #expect(index.selectableSpan(in: a..<b) == modelSpans[a..<b].reduce(0, +))
            }
        }
    }

    @Test(arguments: 0..<6)
    func listAndWaterfallLayoutsMatchBruteForceAndFreshRebuild(seed: UInt64) {
        var rng = TestRNG(seed: 0x5A70_0000 ^ seed)
        let columns: WaterfallLayout.Columns =
            seed.isMultiple(of: 2) ? .fixed(rng.int(in: 1..<5)) : .adaptive(minimumWidth: 130)
        let template = WaterfallLayout(
            columns: columns, columnSpacing: 8, rowSpacing: 6,
            insets: DisplayEdgeInsets(all: 12))
        var waterfall = template
        var list = ListLayout(maxWidth: 640, horizontalPadding: 16)
        var sizes: [CGSize] = []
        var width: CGFloat = 480
        waterfall.setViewportWidth(width)
        list.setViewportWidth(width)

        for step in 0..<(100 * Self.scale) {
            let n = sizes.count
            switch rng.int(in: 0..<6) {
            case 0:
                let lo = rng.int(in: 0..<(n + 1))
                let hi = min(n, lo + rng.int(in: 0..<5))
                let added = (0..<rng.int(in: 0..<6)).map { _ in
                    CGSize(width: 0, height: CGFloat(rng.int(in: 1..<250)))
                }
                waterfall.replaceSizes(in: lo..<hi, with: added)
                list.replaceSizes(in: lo..<hi, with: added)
                sizes.replaceSubrange(lo..<hi, with: added)
            case 1 where n > 0:
                let ups = (0..<rng.int(in: 1..<5)).map { _ in
                    (rng.int(in: 0..<n), CGSize(width: 0, height: CGFloat(rng.int(in: 1..<250))))
                }
                waterfall.setSizes(ups)
                list.setSizes(ups)
                for (i, s) in ups { sizes[i] = s }
            case 2:
                width = CGFloat(rng.pick([0, 20, 240, 480, 900]))
                waterfall.setViewportWidth(width)
                list.setViewportWidth(width)
            default:
                let added = (0..<rng.int(in: 1..<4)).map { _ in
                    CGSize(width: 0, height: CGFloat(rng.int(in: 1..<250)))
                }
                waterfall.replaceSizes(in: n..<n, with: added)
                list.replaceSizes(in: n..<n, with: added)
                sizes += added
            }

            var fresh = template
            fresh.setViewportWidth(width)
            fresh.replaceSizes(in: 0..<0, with: sizes)
            #expect(waterfall.contentSize == fresh.contentSize, "seed \(seed) step \(step)")
            for i in 0..<sizes.count {
                #expect(waterfall.frame(forItemAt: i) == fresh.frame(forItemAt: i))
            }

            let h = max(1, waterfall.contentSize.height)
            let rect = CGRect(
                x: 0, y: CGFloat(rng.int(in: -20..<Int(h) + 20)),
                width: max(1, width), height: CGFloat(rng.int(in: 1..<400)))
            let wfBrute = (0..<waterfall.count).filter { waterfall.frame(forItemAt: $0).intersects(rect) }
            #expect(waterfall.indices(overlapping: rect) == wfBrute, "wf indices seed \(seed) step \(step)")
            if list.columnWidth > 0 {
                let listRect = CGRect(x: -1e5, y: rect.minY, width: 2e5, height: rect.height)
                let lBrute = (0..<list.count).filter { list.frame(forItemAt: $0).intersects(listRect) }
                #expect(list.indices(overlapping: listRect) == lBrute, "list indices seed \(seed) step \(step)")
            }
        }
    }

    @Test(arguments: 0..<4)
    func preparedCacheMatchesNaiveByteAccountingAndProtectsSelection(seed: UInt64) {
        var rng = TestRNG(seed: 0xCAC4_0000 ^ seed)
        var cache = PreparedCache(byteBudget: 8_000)
        var model: [String: Int] = [:]

        for step in 0..<(200 * Self.scale) {
            let id = "k\(rng.int(in: 0..<120))"
            switch rng.int(in: 0..<8) {
            case 0..<4:
                let bytes = rng.int(in: -4..<700)
                cache.insert(
                    PreparedEntry(
                        itemID: id, key: LayoutKey(contentVersion: 0, width: 100, themeVersion: 0),
                        content: SizedBlobPrepared(retainedBytes: bytes)))
                model[id] = bytes
            case 4:
                _ = cache.remove(id)
                model[id] = nil
            case 5:
                cache.markTrimDue()
                let evicted = cache.trim(protecting: ("k1", "k2"), keepRange: 0...400) { key in
                    let idx = Int(key.dropFirst()) ?? 0
                    return CGRect(x: 0, y: CGFloat(idx * 20), width: 100, height: 10)
                }
                for e in evicted {
                    #expect(e.itemID != "k1" && e.itemID != "k2", "evicted protected id at step \(step)")
                    model[e.itemID] = nil
                }
            case 6:
                let keep = (0..<rng.int(in: 0..<12)).map { _ in "k\(rng.int(in: 0..<120))" }
                _ = cache.dropFar(keeping: keep)
                model = model.filter { keep.contains($0.key) }
            default:
                let keep = Set((0..<rng.int(in: 0..<40)).map { _ in "k\(rng.int(in: 0..<120))" })
                _ = cache.removeAll(notIn: keep)
                model = model.filter { keep.contains($0.key) }
            }
            let expectedBytes = model.values.reduce(0) { $0 + max(0, $1) }
            #expect(cache.bytes == expectedBytes && cache.count == model.count, "seed \(seed) step \(step)")
        }
    }

    @Test func layoutQueueMailboxPreservesStrictFIFOOrdering() async {
        // Every combination of urgent / backfill / cancel issued through the synchronous FIFO mailbox
        // must execute in exact issue order without needing caller-side synchronization.
        let delivered = Mutex<[String]>([])
        let queue = LayoutQueue(concurrency: 1) { result, _, _, _ in
            if case .prepared(let entry) = result {
                delivered.withLock { $0.append(entry.itemID) }
            }
        }
        let gate = Gate()
        func job(_ item: any DisplayItem) -> LayoutQueue.Job {
            LayoutQueue.Job(
                id: item.id,
                work: .prepare(
                    LayoutQueue.PrepareRequest(
                        item: item, key: LayoutKey(contentVersion: 1, width: 300, themeVersion: 0),
                        context: DisplayContext(), previous: nil)),
                priority: 0)
        }
        queue.enqueueUrgent([job(GatedItem(id: "hold", gate: gate))], generation: 1)
        let deadline = ContinuousClock.now + .seconds(2)
        while gate.runs == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        // Rapid burst: gen 2 urgent, gen 2 cancel, gen 3 urgent + backfill — strict FIFO must leave only gen 3.
        queue.enqueueUrgent([job(GatedItem(id: "stale-u2"))], generation: 2)
        queue.enqueueBackfill([job(GatedItem(id: "stale-b2"))], generation: 2)
        queue.enqueueCancelAll(urgentGeneration: 3, backfillGeneration: 3)
        queue.enqueueUrgent([job(GatedItem(id: "keep-u4"))], generation: 4)
        queue.enqueueBackfill([job(GatedItem(id: "keep-b4"))], generation: 4)
        await queue.flushMailbox()
        gate.open()

        let waitEnd = ContinuousClock.now + .seconds(2)
        while delivered.withLock({ !Set($0).isSuperset(of: ["hold", "keep-u4", "keep-b4"]) }),
            ContinuousClock.now < waitEnd
        {
            try? await Task.sleep(for: .milliseconds(2))
        }
        let got = Set(delivered.withLock { $0 })
        #expect(got == ["hold", "keep-u4", "keep-b4"])
    }
}

private struct SizedBlobPrepared: DisplayPreparedItem {
    let size = CGSize(width: 100, height: 10)
    let retainedBytes: Int
    func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
}

/// Stateful, shrinkable state-machine fuzzer for `DisplayController` + `DisplayItemMounter`.
///
/// Explicitly exercises every transition that previously escaped unit tests: narrowing width below
/// horizontal padding (`itemWidth == 0`) and widening back, `viewport = nil` mid-`endJump`,
/// collapsed carets across `setItems`/`replaceItems`, `hasCustomGroups` flipping, color-only
/// `setAppearance`, stale/orphaned `storePreparedItem`, `jumpToEnd` (animated/non-animated),
/// inset `WaterfallLayout` width resizes at `y == 0`, and `DisplayItemMounter` `readySpan` staleness.
@Suite(.serialized)
@MainActor
struct StateMachineFuzzTests {
    private static let scale: Int = max(
        1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)

    enum Action: Sendable {
        case append(count: Int, customGroup: Bool)
        case replace(loFrac: Int, removeCount: Int, addCount: Int)
        case streamLast
        case setItems(count: Int, customGroups: Bool, keepPrefix: Bool)
        case selectRange(aFrac: Int, bFrac: Int)
        case selectCollapsedCaret(itemFrac: Int)
        case clearSelection
        case scroll(frac: Int)
        case jumpToEnd(animated: Bool)
        case resizeWidth(CGFloat)
        case liveResizeToggle
        case liveScrollToggle
        case viewportNilToggle
        case themeBump
        case appearanceColorOnly
        case switchLayout(waterfall: Bool)
        case detachReattach
        case storeOrphanedEntry
        case dropFar
        case tick(Int)
        case waitReveal
        case mountAndPlace
    }

    private static func generateActions(seed: UInt64, count: Int) -> [Action] {
        var rng = TestRNG(seed: 0x570A_0000 ^ seed)
        var actions: [Action] = [.append(count: 14, customGroup: false), .waitReveal, .tick(4), .mountAndPlace]
        for _ in 0..<count {
            let roll = rng.int(in: 0..<100)
            let action: Action =
                switch roll {
                case 0..<10: .append(count: rng.int(in: 1..<5), customGroup: rng.chance(30))
                case 10..<18: .replace(loFrac: rng.int(in: 0..<100), removeCount: rng.int(in: 0..<4), addCount: rng.int(in: 0..<4))
                case 18..<26: .streamLast
                case 26..<32: .setItems(count: rng.int(in: 0..<18), customGroups: rng.chance(50), keepPrefix: rng.chance(60))
                case 32..<38: .selectRange(aFrac: rng.int(in: 0..<100), bFrac: rng.int(in: 0..<100))
                case 38..<43: .selectCollapsedCaret(itemFrac: rng.int(in: 0..<100))
                case 43..<47: .clearSelection
                case 47..<54: .scroll(frac: rng.int(in: 0..<101))
                case 54..<60: .jumpToEnd(animated: rng.chance(50))
                case 60..<68:
                    // Explicitly includes narrow widths <= 2 * horizontalPadding (itemWidth == 0).
                    .resizeWidth(rng.pick([20, 36, 260, 380, 520, 720]))
                case 68..<72: .liveResizeToggle
                case 72..<76: .liveScrollToggle
                case 76..<80: .viewportNilToggle
                case 80..<83: .themeBump
                case 83..<86: .appearanceColorOnly
                case 86..<89: .switchLayout(waterfall: rng.chance(50))
                case 89..<92: .detachReattach
                case 92..<94: .storeOrphanedEntry
                case 94..<96: .dropFar
                case 96..<98: .mountAndPlace
                default: .tick(rng.int(in: 1..<5))
                }
            actions.append(action)
        }
        return actions
    }

    private static func replay(
        _ actions: [Action], pinsToEnd: Bool, traceOut: UnsafeMutablePointer<[DisplayController.AbstractState]>? = nil
    ) async -> String? {
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        host.deliversFrameTicks = true
        host.animatesJumps = true
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: ListLayout(horizontalPadding: 20),
                laysOutItems: true,
                concurrency: 2,
                scrollBehavior: ScrollBehavior(
                    anchorEdge: pinsToEnd ? .bottom : .top, pinsToEnd: pinsToEnd)))
        controller.attach(host)
        var trace: [DisplayController.AbstractState] = [controller.abstractState]
        func recordAndCheckTransition(stepLabel: String) -> String? {
            let prev = trace[trace.count - 1]
            let cur = controller.abstractState
            trace.append(cur)
            if prev.phase == "active", cur.phase != "active" {
                return "\(stepLabel): phase regressed from active to \(cur.phase)"
            }
            if prev.phase == "awaitingReveal", cur.phase == "active",
                !(cur.hasItems && cur.viewportPresent && cur.itemWidthPositive)
            {
                return "\(stepLabel): revealed without items/viewport/positive width"
            }
            if cur.urgentGen < prev.urgentGen || cur.backfillGen < prev.backfillGen {
                return "\(stepLabel): non-monotonic generations (\(prev.urgentGen),\(prev.backfillGen)) -> (\(cur.urgentGen),\(cur.backfillGen))"
            }
            if prev.backfill != "running", cur.backfill == "running", cur.backfillGen <= prev.backfillGen {
                return "\(stepLabel): backfill entered running without advancing backfillGen"
            }
            if cur.phase == "awaitingReveal", cur.backfill != "idle" {
                return "\(stepLabel): backfill \(cur.backfill) during awaitingReveal"
            }
            if !cur.viewportPresent, cur.endJump {
                return "\(stepLabel): endJump active while viewport is nil"
            }
            return nil
        }
        let mounter = DisplayItemMounter(container: CALayer())
        var nextID = 0
        var savedViewport = DisplayViewport(size: CGSize(width: 400, height: 300))

        func makeItem(customGroup: Bool) -> TestTextItem {
            nextID += 1
            let id = "m\(nextID)"
            let group = customGroup ? "g\(nextID / 3)" : id
            return TestTextItem(
                id: id, text: "Message \(nextID) with wrapping words for layout checks.",
                groupID: group, isSelectable: !nextID.isMultiple(of: 7))
        }

        func placeIfPossible() {
            guard let vp = host.viewport, !controller.isUpdating, controller.itemWidth > 0 else { return }
            let visible = CGRect(
                x: 0, y: host.viewportTop - vp.topInset, width: vp.size.width, height: vp.size.height)
            if host.isContentVisible {
                controller.ensureVisibleItemsReady(in: visible)
            }
            mounter.invalidate()
            mounter.place(
                controller, visible: visible, documentWidth: vp.size.width,
                appearance: controller.appearance, scale: 2, showsContent: host.isContentVisible)
        }

        for (step, action) in actions.enumerated() {
            let n = controller.items.count
            switch action {
            case .append(let count, let customGroup):
                let added = (0..<count).map { _ in makeItem(customGroup: customGroup) }
                controller.replaceItems(n..<n, with: added)

            case .replace(let loFrac, let removeCount, let addCount):
                let lo = n == 0 ? 0 : (loFrac * n) / 100
                let hi = min(n, lo + removeCount)
                let added = (0..<addCount).map { _ in makeItem(customGroup: false) }
                let caretBefore = controller.selection.flatMap { $0.isEmpty ? $0.anchor : nil }
                controller.replaceItems(lo..<hi, with: added)
                if let caretBefore,
                    let oldIdx = controller.itemIndex.index(for: caretBefore.itemID),
                    oldIdx < lo || oldIdx >= lo + added.count
                {
                    // Collapsed caret on an untouched item must survive replaceItems.
                    if controller.selection == nil {
                        return "step \(step) (\(action)): collapsed caret on untouched item \(caretBefore.itemID) was cleared"
                    }
                }

            case .streamLast:
                guard n > 0, let last = controller.items[n - 1] as? TestTextItem else { break }
                let updated = TestTextItem(
                    id: last.id, text: last.text + " delta", groupID: last.groupID,
                    isSelectable: last.isSelectable)
                controller.updateItems([(n - 1, updated)])

            case .setItems(let count, let customGroups, let keepPrefix):
                var next: [any DisplayItem] = []
                if keepPrefix, n > 0 {
                    next.append(contentsOf: controller.items.prefix(min(n, count / 2)))
                }
                while next.count < count { next.append(makeItem(customGroup: customGroups)) }
                let caretBefore = controller.selection.flatMap { $0.isEmpty ? $0.anchor : nil }
                let caretItemStillPresent = caretBefore.map { c in next.contains { $0.id == c.itemID } } ?? false
                controller.setItems(next)
                if let caretBefore, caretItemStillPresent, controller.selection == nil {
                    return "step \(step) (\(action)): collapsed caret on surviving item \(caretBefore.itemID) was cleared"
                }

            case .selectRange(let aFrac, let bFrac):
                let selectable = controller.items.indices.filter { controller.itemIndex.isSelectable(at: $0) }
                guard !selectable.isEmpty else { break }
                let ia = selectable[(aFrac * selectable.count) / 100]
                let ib = selectable[(bFrac * selectable.count) / 100]
                let lenA = controller.selectableLength(ofItemAt: ia) ?? 0
                let lenB = controller.selectableLength(ofItemAt: ib) ?? 0
                controller.setSelection(
                    DisplaySelection(
                        anchor: TextPosition(itemID: controller.items[ia].id, offset: min(2, lenA)),
                        focus: TextPosition(itemID: controller.items[ib].id, offset: max(0, lenB - 1))))

            case .selectCollapsedCaret(let itemFrac):
                let selectable = controller.items.indices.filter { controller.itemIndex.isSelectable(at: $0) }
                guard !selectable.isEmpty else { break }
                let idx = selectable[(itemFrac * selectable.count) / 100]
                let len = controller.selectableLength(ofItemAt: idx) ?? 0
                controller.setSelection(
                    DisplaySelection(caret: TextPosition(itemID: controller.items[idx].id, offset: len / 2)))

            case .clearSelection:
                controller.setSelection(nil)

            case .scroll(let frac):
                guard let vp = host.viewport else { break }
                let maxTop = max(0, host.documentHeight - vp.visibleHeight)
                host.simulateReaderScroll(to: maxTop * CGFloat(frac) / 100, controller: controller)

            case .jumpToEnd(let animated):
                let beforePlacement = host.placementRequests
                controller.jumpToEnd(animated: animated)
                if !animated, !controller.isAwaitingInitialAlignment, host.viewport != nil,
                    host.placementRequests <= beforePlacement
                {
                    return "step \(step) (\(action)): non-animated jumpToEnd skipped requestPlacement"
                }

            case .resizeWidth(let newWidth):
                savedViewport.size.width = newWidth
                guard host.viewport != nil else { break }
                let wasAtTopInsetWaterfall =
                    !controller.isAwaitingInitialAlignment && !controller.isFollowing
                    && controller.layout is WaterfallLayout && host.viewportTop == 0
                    && controller.itemWidth > 0 && newWidth > 60
                host.viewport = savedViewport
                controller.viewportDidChange()
                if wasAtTopInsetWaterfall, host.viewportTop > 0.5 {
                    return "step \(step) (\(action)): top-of-inset WaterfallLayout jumped to \(host.viewportTop)"
                }

            case .liveResizeToggle:
                host.inLiveResize.toggle()
                if !host.inLiveResize { controller.liveResizeDidEnd() }

            case .liveScrollToggle:
                host.isLiveScrolling.toggle()
                if host.isLiveScrolling {
                    controller.noteActivity()
                } else {
                    controller.liveScrollDidEnd()
                }

            case .viewportNilToggle:
                if host.viewport != nil {
                    host.viewport = nil
                    controller.viewportDidChange()
                } else {
                    host.viewport = savedViewport
                    controller.viewportDidChange()
                }

            case .themeBump:
                controller.setTheme("t\(step)", version: controller.appearance.themeVersion + 1)

            case .appearanceColorOnly:
                let cur = controller.appearance
                let tint = CGColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 0.35)
                controller.setAppearance(
                    DisplayAppearance(
                        isDark: cur.isDark, selectionColor: tint,
                        inactiveSelectionColor: cur.inactiveSelectionColor, colors: cur.colors,
                        theme: cur.theme, themeVersion: cur.themeVersion))

            case .switchLayout(let waterfall):
                let nextLayout: any DisplayLayout =
                    waterfall
                    ? WaterfallLayout(
                        columns: .fixed(2), columnSpacing: 8, rowSpacing: 8,
                        insets: DisplayEdgeInsets(all: 12))
                    : ListLayout(horizontalPadding: 20)
                controller.setLayout(nextLayout)

            case .detachReattach:
                let saved = controller.savedPlace()
                controller.detach(host)
                if let saved { controller.restoreSavedPlace(saved) }
                controller.attach(host)

            case .storeOrphanedEntry:
                controller.storePreparedItem(
                    PreparedEntry(
                        itemID: "never-existed-\(step)",
                        key: LayoutKey(contentVersion: 99, width: 300, themeVersion: 0),
                        content: EmptyPreparedItem(width: 300, height: 40)))

            case .dropFar:
                controller.dropFarPreparedItems(from: controller.viewportTop, screen: savedViewport.visibleHeight)

            case .tick(let count):
                for _ in 0..<count where host.needsFrameUpdates {
                    controller.frameDidTick()
                }

            case .waitReveal:
                let revealEnd = ContinuousClock.now + .milliseconds(300)
                while controller.isAwaitingInitialAlignment, !controller.items.isEmpty,
                    ContinuousClock.now < revealEnd
                {
                    if host.needsFrameUpdates { controller.frameDidTick() }
                    try? await Task.sleep(for: .milliseconds(2))
                }

            case .mountAndPlace:
                placeIfPossible()
            }

            // Per-step invariant & TLA+ transition checks.
            if let transitionErr = recordAndCheckTransition(stepLabel: "step \(step) (\(action))") {
                return transitionErr
            }
            let violations = controller.checkInvariants(checkFullIndex: true)
            if !violations.isEmpty {
                return "step \(step) (\(action)): \(violations.joined(separator: "; "))"
            }
            if host.selectedTextWillChangeCount != host.selectedTextDidChangeCount {
                return "step \(step) (\(action)): mismatched willChange (\(host.selectedTextWillChangeCount)) vs didChange (\(host.selectedTextDidChangeCount))"
            }
            if host.needsFrameUpdates != controller.desiredFrameUpdates {
                return "step \(step) (\(action)): host.needsFrameUpdates (\(host.needsFrameUpdates)) != desired (\(controller.desiredFrameUpdates))"
            }
            // Verify mounted layers never show stale content for their claimed key.
            for case let layer as DisplayItemLayer in (mounter.container.sublayers ?? []) {
                guard let id = layer.itemID else { continue }
                guard let idx = controller.itemIndex.index(for: id) else { continue }
                if let key = layer.layoutKey, key == controller.currentKey(forItemAt: idx),
                    let entry = controller.preparedEntry(forItemID: id), entry.key == key,
                    abs(entry.size.height - layer.content.size.height) > 0.01
                {
                    return "step \(step) (\(action)): mounted layer \(id) height \(layer.content.size.height) != cached \(entry.size.height)"
                }
            }
        }

        // End-of-run convergence check: end gestures, restore positive viewport, clear selection, settle.
        if host.inLiveResize {
            host.inLiveResize = false
            controller.liveResizeDidEnd()
        }
        if host.isLiveScrolling {
            host.isLiveScrolling = false
            controller.liveScrollDidEnd()
        }
        if host.viewport == nil || controller.itemWidth == 0 {
            savedViewport.size.width = 400
            host.viewport = savedViewport
            controller.viewportDidChange()
        }
        controller.setSelection(nil)

        let deadline = ContinuousClock.now + .seconds(2)
        var quietFrames = 0
        while ContinuousClock.now < deadline {
            if host.needsFrameUpdates { controller.frameDidTick() }
            let inboxEmpty = controller.layoutInbox.state.withLock { $0.items.isEmpty && !$0.isDrainScheduled }
            let quiet =
                inboxEmpty && !controller.hasPendingInboxDrain && controller.activity == .idle
                && !host.needsFrameUpdates && controller.endJump == nil
                && controller.backfill == .idle && controller.deferredBackfillResults.isEmpty
                && (controller.items.isEmpty || !controller.isAwaitingInitialAlignment)
            if quiet {
                quietFrames += 1
                if quietFrames >= 8 { break }
            } else {
                quietFrames = 0
            }
            try? await Task.sleep(for: .milliseconds(2))
        }

        if let transitionErr = recordAndCheckTransition(stepLabel: "final convergence") {
            return transitionErr
        }
        traceOut?.pointee = trace
        let finalViolations = controller.checkInvariants(checkFullIndex: true)
        if !finalViolations.isEmpty {
            return "final invariants: \(finalViolations.joined(separator: "; "))"
        }
        if host.needsFrameUpdates { return "convergence: needsFrameUpdates stayed true" }
        if controller.activity != .idle { return "convergence: activity stuck at \(controller.activity)" }
        if controller.backfill != .idle { return "convergence: backfill stuck at \(controller.backfill)" }
        if !controller.deferredBackfillResults.isEmpty {
            return "convergence: \(controller.deferredBackfillResults.count) deferred backfill results stranded"
        }
        if !controller.items.isEmpty, controller.isAwaitingInitialAlignment {
            return "convergence: stuck awaiting initial alignment"
        }
        return nil
    }

    /// Delta-debugging shrinker: reduces a failing trace to a minimal reproducing subsequence.
    private static func shrink(
        _ actions: [Action], pinsToEnd: Bool
    ) async -> (minimal: [Action], error: String) {
        var current = actions
        var lastError = await replay(current, pinsToEnd: pinsToEnd) ?? "unknown"
        var chunk = max(1, current.count / 2)
        while chunk >= 1 {
            var i = 0
            var shrunk = false
            while i < current.count, current.count > 1 {
                let end = min(current.count, i + chunk)
                var candidate = current
                candidate.removeSubrange(i..<end)
                if let err = await replay(candidate, pinsToEnd: pinsToEnd) {
                    current = candidate
                    lastError = err
                    shrunk = true
                } else {
                    i += chunk
                }
            }
            if !shrunk { chunk /= 2 }
        }
        return (current, lastError)
    }

    @Test(arguments: 0..<6)
    func controllerStateMachineFuzzAndConvergence(seed: UInt64) async {
        let pinsToEnd = seed.isMultiple(of: 2)
        let actions = Self.generateActions(seed: seed, count: 60 * Self.scale)
        if let error = await Self.replay(actions, pinsToEnd: pinsToEnd) {
            let (minimal, shrunkError) = await Self.shrink(actions, pinsToEnd: pinsToEnd)
            Issue.record(
                """
                StateMachineFuzz failed (seed=\(seed), pinsToEnd=\(pinsToEnd)):
                Original: \(error)
                Shrunk (\(minimal.count) steps): \(shrunkError)
                Trace: \(minimal.map { String(describing: $0) }.joined(separator: " -> "))
                """)
        }
    }

    @Test func controllerTraceRefinesTLASpec() async throws {
        // Exercises every abstract transition in ControllerQueue.tla in a real DisplayController
        // and optionally writes a TLA+ TraceData module for TLC trace validation.
        let actions: [Action] = [
            .themeBump,
            .append(count: 16, customGroup: false),
            .waitReveal,
            .tick(4),
            .mountAndPlace,
            .scroll(frac: 0),
            .jumpToEnd(animated: true),
            .viewportNilToggle,
            .viewportNilToggle,
            .resizeWidth(20),
            .resizeWidth(420),
            .selectRange(aFrac: 10, bFrac: 60),
            .streamLast,
            .clearSelection,
            .liveResizeToggle,
            .resizeWidth(500),
            .liveResizeToggle,
            .liveScrollToggle,
            .scroll(frac: 40),
            .liveScrollToggle,
            .themeBump,
            .tick(6),
            .mountAndPlace,
        ]
        var trace: [DisplayController.AbstractState] = []
        let err = await Self.replay(actions, pinsToEnd: true, traceOut: &trace)
        #expect(err == nil, "Trace replay error: \(err ?? "")")
        #expect(trace.count >= 20)
        if let outPath = ProcessInfo.processInfo.environment["AQUADISPLAY_TLA_TRACE_OUT"], !outPath.isEmpty {
            let body = trace.map { "  " + $0.tlaRecord }.joined(separator: ",\n")
            let module = """
                ---------------------------- MODULE TraceData ----------------------------
                Trace == <<
                \(body)
                >>
                ==========================================================================
                """
            try module.write(toFile: outPath, atomically: true, encoding: .utf8)
        }
    }
}
