import CoreGraphics
import Foundation
import QuartzCore
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

/// Random edits to the parts of `DisplayController`, each compared with a simple slow version.
@Suite struct DataStructureOracleTests {
    @Test(arguments: 0..<6)
    func itemIndexMatchesNaiveArrayModel(seed: UInt64) {
        var rng = TestRNG(seed: 0x1D30_0000 ^ seed)
        var index = ItemIndex()
        var modelIDs: [String] = []
        var modelGroups: [String] = []
        var spans = SelectableSpans()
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

        for step in 0..<(150 * fuzzScale) {
            let n = modelIDs.count
            switch rng.int(in: 0..<10) {
            case 0:
                let custom = rng.chance(50)
                let (ids, groups, newSpans) = randomRun(rng.int(in: 0..<30), customGroups: custom)
                index.replaceAll(ids: ids, groups: custom ? groups : nil)
                spans.forget(after: 0)
                modelIDs = ids
                modelGroups = groups
                modelSpans = newSpans
            case 1 where n > 0:
                let k = rng.int(in: 0..<n)
                let span = rng.chance(20) ? 0 : 1 + rng.int(in: 0..<40)
                spans.forget(after: k)
                modelSpans[k] = span
            default:
                let lo = rng.int(in: 0..<(n + 1))
                let hi = min(n, lo + rng.int(in: 0..<6))
                let (ids, groups, newSpans) = randomRun(rng.int(in: 0..<6), customGroups: rng.chance(60))
                index.replace(lo..<hi, ids: ids, groups: groups)
                spans.forget(after: lo)
                modelIDs.replaceSubrange(lo..<hi, with: ids)
                modelGroups.replaceSubrange(lo..<hi, with: groups)
                modelSpans.replaceSubrange(lo..<hi, with: newSpans)
            }

            #expect(index.ids == modelIDs, "seed \(seed) step \(step)")
            let wrongIDs = idPool.filter { index.index(for: $0) != modelIDs.firstIndex(of: $0) }
            #expect(wrongIDs.isEmpty, "seed \(seed) step \(step)")
            let wrongGroups = groupPool.filter { index.groupStart(for: $0) != modelGroups.firstIndex(of: $0) }
            #expect(wrongGroups.isEmpty, "seed \(seed) step \(step)")
            let m = modelIDs.count
            for _ in 0..<rng.pick([0, 3]) {
                let a = rng.int(in: 0..<(m + 1))
                let b = rng.int(in: a..<(m + 1))
                #expect(spans.sum(in: a..<b) { modelSpans[$0] } == modelSpans[a..<b].reduce(0, +))
            }
        }
    }

    @Test(arguments: 0..<6)
    func layoutsMatchOnesBuiltAtOnce(seed: UInt64) {
        compareWithRebuilt(ListLayout(maxWidth: 640, horizontalPadding: 16), seed: seed)
    }

    private func compareWithRebuilt(_ empty: ListLayout, seed: UInt64) {
        var rng = TestRNG(seed: 0x5A70_0000 ^ seed)
        var (layout, width) = (empty, CGFloat(480))
        layout.setViewportWidth(width)
        func randomSizes(_ count: Range<Int>) -> [CGSize] {
            (0..<rng.int(in: count)).map { _ in CGSize(width: 0, height: CGFloat(rng.int(in: 1..<250))) }
        }
        var sizes = randomSizes(40..<41)
        layout.replaceSizes(in: 0..<0, with: sizes)

        for step in 0..<(100 * fuzzScale) {
            let count = sizes.count
            switch rng.int(in: 0..<10) {
            case 0..<5:
                let start = rng.int(in: 0..<(count + 1))
                let range = start..<min(count, start + rng.int(in: 0..<5))
                let added = randomSizes(0..<(count > 120 ? 3 : 6))
                layout.replaceSizes(in: range, with: added)
                sizes.replaceSubrange(range, with: added)
            case 5..<8 where count > 0:
                let updates = randomSizes(1..<5).map { (index: rng.int(in: 0..<count), size: $0) }
                layout.setSizes(updates)
                for update in updates { sizes[update.index] = update.size }
            case 8:
                width = rng.pick([0, 20, 240, 480, 900])
                layout.setViewportWidth(width)
            default:
                let added = randomSizes(1..<4)
                layout.replaceSizes(in: count..<count, with: added)
                sizes += added
            }

            var rebuilt = empty
            rebuilt.setViewportWidth(width)
            rebuilt.replaceSizes(in: 0..<0, with: sizes)
            let frames = sizes.indices.map { rebuilt.frame(forItemAt: $0) }
            #expect(layout.totalHeight == rebuilt.totalHeight, "seed \(seed) step \(step)")
            #expect(sizes.indices.map { layout.frame(forItemAt: $0) } == frames, "seed \(seed) step \(step)")

            guard width >= 240 else { continue }
            let point = CGPoint(
                x: CGFloat(rng.int(in: 0..<Int(width))) + 0.25, y: CGFloat(rng.int(in: -20..<(Int(layout.totalHeight) + 20))))
            let rect = CGRect(x: 0, y: point.y, width: width, height: CGFloat(rng.int(in: 1..<400)))
            #expect(
                layout.indices(overlapping: rect) == frames.indices.filter { frames[$0].intersects(rect) },
                "seed \(seed) step \(step) \(rect)")
            #expect(layout.index(at: point) == frames.firstIndex { $0.contains(point) }, "seed \(seed) step \(step) \(point)")
        }
    }
}

/// Random calls to `DisplayController` in every state a host can bring it to, also those a real view
/// can't reach on purpose: no width, no viewport, and a touch that nothing reports.
@Suite(.serialized)
@MainActor
struct StateMachineFuzzTests {
    enum Action: Sendable {
        case append(count: Int, customGroup: Bool)
        case replace(loFrac: Int, removeCount: Int, addCount: Int)
        case streamLast
        case setItems(count: Int, customGroups: Bool, keepPrefix: Bool)
        case selectRange(aFrac: Int, bFrac: Int)
        case selectCollapsedCaret(itemFrac: Int)
        case clearSelection
        case scroll(frac: Int)
        case jumpToEnd
        case scrollToItem(frac: Int)
        case resizeWidth(CGFloat)
        case liveScrollToggle
        case silentTouch(themeBump: Bool)
        case viewportNilToggle
        case themeBump
        case appearanceColorOnly
        case switchLayout(isNarrow: Bool)
        case detachReattach
        case storeOrphanedEntry
        case dropFar
        case wait(Int)
        case waitReveal
        case mountAndPlace
    }

    private static func generateActions(seed: UInt64, count: Int) -> [Action] {
        var rng = TestRNG(seed: 0x570A_0000 ^ seed)
        var actions: [Action] = [.append(count: 14, customGroup: false), .waitReveal, .wait(4), .mountAndPlace]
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
                case 54..<57: .jumpToEnd
                case 57..<60: .scrollToItem(frac: rng.int(in: 0..<100))
                case 60..<68:
                    // Explicitly includes narrow widths <= 2 * horizontalPadding (itemWidth == 0).
                    .resizeWidth(rng.pick([20, 36, 260, 380, 520, 720]))
                case 68..<76: .liveScrollToggle
                case 76..<80: .viewportNilToggle
                case 80..<83: .themeBump
                case 83..<86: .appearanceColorOnly
                case 86..<89: .switchLayout(isNarrow: rng.chance(50))
                case 89..<92: .detachReattach
                case 92..<94: .storeOrphanedEntry
                case 94..<96: .dropFar
                case 96..<97: .silentTouch(themeBump: rng.chance(50))
                case 97..<98: .mountAndPlace
                default: .wait(rng.int(in: 1..<5))
                }
            actions.append(action)
        }
        return actions
    }

    private static func replay(
        _ actions: [Action], pinsToEnd: Bool, isAlwaysLate: Bool
    ) async -> String? {
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: ListLayout(horizontalPadding: 20),
                laysOutItems: true,
                scrollBehavior: ScrollBehavior(
                    anchorEdge: pinsToEnd ? .bottom : .top, pinsToEnd: pinsToEnd)))
        if isAlwaysLate { controller.longestWait = 0 }
        controller.attach(host)
        var wasShown = false
        func checkTransition(_ step: String) -> String? {
            defer { wasShown = !controller.isAwaitingInitialAlignment }
            if wasShown, controller.isAwaitingInitialAlignment { return "\(step): hidden again" }
            if !wasShown, !controller.isAwaitingInitialAlignment,
                controller.items.isEmpty || host.viewport == nil || controller.itemWidth <= 0
            {
                return "\(step): shown without items, viewport, or width"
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
                let selectable = controller.items.indices.filter { controller.isSelectable(at: $0) }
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
                let selectable = controller.items.indices.filter { controller.isSelectable(at: $0) }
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

            case .jumpToEnd:
                let beforePlacement = host.placementRequests
                controller.jumpToEnd()
                if !controller.isAwaitingInitialAlignment, host.viewport != nil,
                    host.placementRequests <= beforePlacement
                {
                    return "step \(step) (\(action)): jumpToEnd skipped requestPlacement"
                }

            case .scrollToItem(let frac):
                guard !controller.items.isEmpty else { break }
                controller.scrollToItem(controller.items[controller.items.count * frac / 100].id)

            case .resizeWidth(let newWidth):
                savedViewport.size.width = newWidth
                guard host.viewport != nil else { break }
                host.viewport = savedViewport
                controller.viewportDidChange()

            case .liveScrollToggle:
                host.isLiveScrolling.toggle()
                if !host.isLiveScrolling { controller.liveScrollDidEnd() }

            case .silentTouch(let themeBump):
                // UIScrollView tracks a resting finger without telling its delegate, and anything
                // can run between the lift and the next frame.
                guard !host.isLiveScrolling else { break }
                host.isLiveScrolling = true
                if themeBump {
                    controller.setTheme(nil, version: controller.appearance.themeVersion + 1)
                }
                try? await Task.sleep(for: .milliseconds(1))
                if let error = checkTransition("step \(step) (touch held)") {
                    return error
                }
                host.isLiveScrolling = false
                controller.updating {}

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

            case .switchLayout(let isNarrow):
                controller.setLayout(ListLayout(maxWidth: isNarrow ? 240 : nil, horizontalPadding: 20))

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
                controller.dropFarPreparedItems()

            case .wait(let milliseconds):
                try? await Task.sleep(for: .milliseconds(milliseconds))

            case .waitReveal:
                let revealEnd = ContinuousClock.now + .milliseconds(300)
                while controller.isAwaitingInitialAlignment, !controller.items.isEmpty,
                    ContinuousClock.now < revealEnd
                {
                    try? await Task.sleep(for: .milliseconds(2))
                }

            case .mountAndPlace:
                placeIfPossible()
            }

            // Per-step invariant and transition checks.
            if let error = checkTransition("step \(step) (\(action))") {
                return error
            }
            let violations = controller.checkInvariants(checkFullIndex: true)
            if !violations.isEmpty {
                return "step \(step) (\(action)): \(violations.joined(separator: "; "))"
            }
            if host.selectedTextWillChangeCount != host.selectedTextDidChangeCount {
                return "step \(step) (\(action)): mismatched willChange (\(host.selectedTextWillChangeCount)) vs didChange (\(host.selectedTextDidChangeCount))"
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
        if host.isLiveScrolling {
            host.isLiveScrolling = false
            controller.liveScrollDidEnd()
        }
        if let error = checkTransition("gestures end") { return error }
        if host.viewport == nil || controller.itemWidth == 0 {
            savedViewport.size.width = 400
            host.viewport = savedViewport
            controller.viewportDidChange()
        }
        controller.setSelection(nil)

        // Last, a finger that only rests while the theme changes. UIKit doesn't report that it lifts.
        host.isLiveScrolling = true
        controller.setTheme(nil, version: controller.appearance.themeVersion + 1)
        host.isLiveScrolling = false
        controller.updating {}

        let deadline = ContinuousClock.now + .seconds(60)
        while !controller.isIdle, !controller.items.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        if !controller.items.isEmpty, !controller.isIdle { return "convergence: still busy" }
        // What is near the view is ready, also what came near as rows got their real heights.
        if !controller.items.isEmpty, let viewport = host.viewport {
            for index in controller.layout.indices(overlapping: controller.viewRect(viewport).insetBy(dx: 0, dy: -300))
            where controller.preparedEntry(forItemAt: index)?.key != controller.currentKey(forItemAt: index) {
                return "convergence: \(controller.items[index].id) near the view is not laid out"
            }
        }

        if let error = checkTransition("final convergence") {
            return error
        }
        let finalViolations = controller.checkInvariants(checkFullIndex: true)
        if !finalViolations.isEmpty {
            return "final invariants: \(finalViolations.joined(separator: "; "))"
        }
        return nil
    }

    /// Delta-debugging shrinker: reduces a failing trace to a minimal reproducing subsequence.
    private static func shrink(
        _ actions: [Action], pinsToEnd: Bool, isAlwaysLate: Bool
    ) async -> (minimal: [Action], error: String) {
        var current = actions
        var lastError = await replay(current, pinsToEnd: pinsToEnd, isAlwaysLate: isAlwaysLate) ?? "unknown"
        var chunk = max(1, current.count / 2)
        while chunk >= 1 {
            var i = 0
            var shrunk = false
            while i < current.count, current.count > 1 {
                let end = min(current.count, i + chunk)
                var candidate = current
                candidate.removeSubrange(i..<end)
                if let err = await replay(candidate, pinsToEnd: pinsToEnd, isAlwaysLate: isAlwaysLate) {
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
        // No frame waits for anything while the reader scrolls.
        let isAlwaysLate = seed >= 4
        let actions = Self.generateActions(seed: seed, count: 60 * fuzzScale)
        if let error = await Self.replay(actions, pinsToEnd: pinsToEnd, isAlwaysLate: isAlwaysLate) {
            let (minimal, shrunkError) = await Self.shrink(actions, pinsToEnd: pinsToEnd, isAlwaysLate: isAlwaysLate)
            Issue.record(
                """
                StateMachineFuzz failed (seed=\(seed), pinsToEnd=\(pinsToEnd), isAlwaysLate=\(isAlwaysLate)):
                Original: \(error)
                Shrunk (\(minimal.count) steps): \(shrunkError)
                Trace: \(minimal.map { String(describing: $0) }.joined(separator: " -> "))
                """)
        }
    }
}
