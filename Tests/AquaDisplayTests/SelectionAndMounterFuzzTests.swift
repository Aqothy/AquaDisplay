import CoreGraphics
import Foundation
import QuartzCore
import Testing

@testable import AquaDisplay
@testable import AquaText

/// Stateful fuzz oracles for `DisplayController` cross-item selection edits (including `dragAnchor`,
/// expandables, non-selectable dividers, and exact `selectedTextWillChange` / `selectedTextDidChange`
/// prediction) and `DisplayItemMounter` + `DisplayItemLayer` + `BandRasterizer` lifecycle.
@Suite(.serialized)
@MainActor
struct SelectionAndMounterFuzzTests {
    private static let scale: Int = max(
        1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)

    private struct FuzzPlaceholder: ExpandableDisplayItem, SelectableDisplayItem, Equatable, Sendable {
        let id: String
        let parts: [String]
        var groupID: String { id }
        var isSelectable: Bool { true }

        func isContentEqual(to other: any DisplayItem) -> Bool {
            (other as? Self) == self
        }

        func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
            CGSize(width: constraint.width, height: CGFloat(max(24, parts.count * 24)))
        }

        func prepare(
            for constraint: DisplaySizeConstraint, context: DisplayContext,
            previous: DisplayPreviousPrepared?
        ) -> any DisplayPreparedItem {
            EmptyPreparedItem(width: constraint.width, height: CGFloat(max(24, parts.count * 24)))
        }

        func expand(context: DisplayContext) -> [any DisplayItem] {
            parts.enumerated().map { idx, text in
                TestTextItem(id: "\(id)#\(idx)", text: text, groupID: id)
            }
        }

        func selectableUTF16Length(context: DisplayContext) -> Int? {
            parts.joined(separator: "\n").utf16.count
        }

        func selectableText(context: DisplayContext) -> String? {
            parts.joined(separator: "\n")
        }

        func renderedSelectableText(context: DisplayContext) -> String? {
            parts.joined(separator: "\n")
        }
    }

    private static func orderedDocumentText(in controller: DisplayController) -> String? {
        guard let ends = controller.orderedSelection() else { return nil }
        let start = TextPosition(
            itemID: controller.items[ends.start.index].id, offset: ends.start.offset)
        let end = TextPosition(
            itemID: controller.items[ends.end.index].id, offset: ends.end.offset)
        return controller.text(from: start, to: end)
    }

    @Test(arguments: 0..<5)
    func selectionEditsExactNotificationAndBoundsOracle(seed: UInt64) {
        var rng = TestRNG(seed: 0x5E1E_0000 ^ seed)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 420, height: 320)))
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: ListLayout(horizontalPadding: 12),
                laysOutItems: false,
                scrollBehavior: seed.isMultiple(of: 2) ? .bottomPinned : .default))
        controller.attach(host)

        let snippets = [
            "Alpha beta gamma", "Delta epsilon", "日本語テスト", "مرحبا بالعالم",
            "café 👩🏽‍💻", "Line one\nLine two", "Short", "",
        ]
        var nextID = 0
        func makeItem() -> any DisplayItem {
            nextID += 1
            let roll = rng.int(in: 0..<10)
            if roll == 0 {
                return FuzzPlaceholder(
                    id: "ph\(nextID)",
                    parts: [rng.pick(snippets), rng.pick(snippets)])
            }
            return TestTextItem(
                id: "t\(nextID)", text: rng.pick(snippets),
                groupID: roll < 3 ? "g\(nextID / 3)" : "t\(nextID)",
                isSelectable: roll != 1)
        }

        func pickSelection() -> DisplaySelection? {
            let selectable = controller.items.indices.filter { controller.itemIndex.isSelectable(at: $0) }
            guard !selectable.isEmpty else { return nil }
            let ia = rng.pick(selectable)
            let ib = rng.chance(30) ? ia : rng.pick(selectable)
            let lenA = controller.selectableLength(ofItemAt: ia) ?? 0
            let lenB = controller.selectableLength(ofItemAt: ib) ?? 0
            let offA = lenA == 0 ? 0 : rng.int(in: 0..<(lenA + 1))
            let offB = lenB == 0 ? 0 : rng.int(in: 0..<(lenB + 1))
            return DisplaySelection(
                anchor: TextPosition(itemID: controller.items[ia].id, offset: offA),
                focus: TextPosition(itemID: controller.items[ib].id, offset: offB))
        }

        controller.setItems((0..<10).map { _ in makeItem() })

        for step in 0..<(120 * Self.scale) {
            if rng.chance(35) {
                controller.setSelection(rng.chance(85) ? pickSelection() : nil)
            }
            if rng.chance(25) {
                controller.dragAnchor = rng.chance(70) ? pickSelection() : nil
            }

            let textBefore = Self.orderedDocumentText(in: controller) ?? ""
            let willBefore = host.selectedTextWillChangeCount
            let didBefore = host.selectedTextDidChangeCount
            let n = controller.items.count

            switch rng.int(in: 0..<6) {
            case 0:
                let lo = n == 0 ? 0 : rng.int(in: 0..<(n + 1))
                let hi = min(n, lo + rng.int(in: 0..<5))
                let added = (0..<rng.int(in: 0..<5)).map { _ in makeItem() }
                controller.replaceItems(lo..<hi, with: added)

            case 1 where n > 0:
                let count = rng.int(in: 1..<min(5, n + 1))
                var updates: [(index: Int, item: any DisplayItem)] = []
                var used: Set<Int> = []
                for _ in 0..<count {
                    let idx = rng.int(in: 0..<n)
                    guard used.insert(idx).inserted else { continue }
                    if let existing = controller.items[idx] as? TestTextItem {
                        let nextText =
                            rng.chance(50) ? existing.text + " +" : rng.pick(snippets)
                        updates.append(
                            (
                                idx,
                                TestTextItem(
                                    id: existing.id, text: nextText, groupID: existing.groupID,
                                    isSelectable: existing.isSelectable)
                            ))
                    }
                }
                if !updates.isEmpty { controller.updateItems(updates) }

            case 2:
                var next: [any DisplayItem] = []
                for item in controller.items where rng.chance(55) { next.append(item) }
                for _ in 0..<rng.int(in: 0..<5) { next.append(makeItem()) }
                controller.setItems(next)

            case 3 where n > 0:
                // Batched multi-step edit inside `updating`: host must still hear balanced will/did.
                controller.updating {
                    let lo = rng.int(in: 0..<n)
                    controller.replaceItems(lo..<min(n, lo + 2), with: [makeItem()])
                    if !controller.items.isEmpty {
                        let last = controller.items.count - 1
                        if let existing = controller.items[last] as? TestTextItem {
                            controller.updateItems([
                                (
                                    last,
                                    TestTextItem(
                                        id: existing.id, text: existing.text + "!",
                                        groupID: existing.groupID, isSelectable: existing.isSelectable)
                                )
                            ])
                        }
                    }
                }

            case 4 where n > 0:
                // Split or merge text across items with identical concatenated content.
                let idx = rng.int(in: 0..<n)
                if let existing = controller.items[idx] as? TestTextItem, existing.isSelectable,
                    existing.text.count >= 4
                {
                    let mid = existing.text.index(existing.text.startIndex, offsetBy: existing.text.count / 2)
                    let left = TestTextItem(id: "sL\(nextID)", text: String(existing.text[..<mid]))
                    let right = TestTextItem(id: "sR\(nextID)", text: String(existing.text[mid...]))
                    nextID += 1
                    controller.replaceItems(idx..<(idx + 1), with: [left, right])
                }

            default:
                // Exercise selection queries and copy paths.
                _ = controller.selectedText()
                _ = controller.selectionContext()
                _ = controller.currentSelectionRects(fullWidth: false)
                _ = controller.currentSelectionRects(fullWidth: true)
            }

            let textAfter = Self.orderedDocumentText(in: controller) ?? ""
            let willDelta = host.selectedTextWillChangeCount - willBefore
            let didDelta = host.selectedTextDidChangeCount - didBefore

            #expect(
                willDelta == didDelta,
                "seed=\(seed) step=\(step): unbalanced willChange (\(willDelta)) vs didChange (\(didDelta))")
            #expect(
                willDelta <= 1,
                "seed=\(seed) step=\(step): batch emitted \(willDelta) willChange notifications")
            if textBefore != textAfter {
                #expect(
                    willDelta == 1,
                    "seed=\(seed) step=\(step): selected text changed (\(textBefore.debugDescription) -> \(textAfter.debugDescription)) without selectedTextWillChange"
                )
            }

            let violations = controller.checkInvariants(checkFullIndex: true)
            #expect(violations.isEmpty, "seed=\(seed) step=\(step): \(violations.joined(separator: "; "))")
        }
    }

    @Test(arguments: 0..<3)
    func mounterBandAndRasterizerLifecycleFuzz(seed: UInt64) {
        var rng = TestRNG(seed: 0xB4AD_0000 ^ seed)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 360, height: 320)))
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: ListLayout(horizontalPadding: 16), laysOutItems: false))
        controller.attach(host)
        let container = CALayer()
        let mounter = DisplayItemMounter(container: container)

        func makeTextItem(id: String, lines: Int) -> TextItem {
            let text = (0..<lines).map { "Item \(id) line \($0) with wrapped text content." }.joined(separator: "\n")
            return TextItem(id: id, text: text)
        }

        var items: [TextItem] = (0..<16).map { makeTextItem(id: "r\($0)", lines: $0 == 5 ? 8 : 2) }
        // Add an oversized item (>4096 pt tall) to exercise DisplayItemLayer's selection window clamping.
        items.append(makeTextItem(id: "tall", lines: 260))
        controller.setItems(items)

        func prepareAllAtCurrentWidth() {
            let w = controller.itemWidth
            guard w > 0 else { return }
            let constraint = DisplaySizeConstraint(width: w)
            for (idx, item) in controller.items.enumerated() {
                let prev = controller.preparedEntry(forItemAt: idx).map { DisplayPreviousPrepared.resized($0.content) }
                let prepared = item.prepare(for: constraint, context: controller.context, previous: prev)
                controller.storePreparedItem(
                    PreparedEntry(
                        itemID: item.id, key: controller.currentKey(forItemAt: idx), content: prepared))
            }
        }

        prepareAllAtCurrentWidth()
        var currentViewport = DisplayViewport(size: CGSize(width: 360, height: 320))

        for step in 0..<(60 * Self.scale) {
            switch rng.int(in: 0..<9) {
            case 0..<3:
                let maxY = max(0, controller.layout.totalHeight - currentViewport.visibleHeight)
                let y = maxY * CGFloat(rng.int(in: 0..<101)) / 100
                let visible = CGRect(x: 0, y: y, width: currentViewport.size.width, height: currentViewport.size.height)
                mounter.place(
                    controller, visible: visible, documentWidth: currentViewport.size.width,
                    appearance: controller.appearance, scale: 2, showsContent: true)

            case 3:
                let newW = CGFloat(rng.pick([220, 360, 520]))
                currentViewport.size.width = newW
                host.viewport = currentViewport
                controller.viewportDidChange()
                prepareAllAtCurrentWidth()
                mounter.invalidate()

            case 4:
                // Stream-grow an item in place to exercise `unchangedHeight` partial band preservation.
                let idx = rng.int(in: 0..<controller.items.count)
                let id = controller.items[idx].id
                let grown = makeTextItem(id: id, lines: rng.int(in: 2..<14))
                let prepared = grown.prepare(
                    for: DisplaySizeConstraint(width: controller.itemWidth),
                    context: controller.context,
                    previous: controller.preparedEntry(forItemAt: idx).map { .updated($0.content) })
                controller.updateItems([(idx, grown)], prepared: [id: prepared])
                mounter.invalidate()

            case 5:
                // Select across the oversized >4096pt item and normal items.
                if rng.chance(70) {
                    let tallIdx = controller.index(forItemID: "tall") ?? 0
                    let len = controller.selectableLength(ofItemAt: tallIdx) ?? 10
                    controller.setSelection(
                        DisplaySelection(
                            anchor: TextPosition(itemID: "r0", offset: 0),
                            focus: TextPosition(itemID: "tall", offset: max(0, len - 5))))
                } else {
                    controller.setSelection(nil)
                }
                mounter.showSelection(controller)

            case 6:
                // Flip light/dark appearance (same themeVersion) and verify redraw.
                let cur = controller.appearance
                controller.setAppearance(
                    DisplayAppearance(
                        isDark: !cur.isDark, selectionColor: cur.selectionColor,
                        inactiveSelectionColor: cur.inactiveSelectionColor, colors: cur.colors,
                        theme: cur.theme, themeVersion: cur.themeVersion))
                mounter.invalidate()

            case 7:
                // Release offscreen bands and layers (simulates memory warning).
                let visible = CGRect(x: 0, y: 0, width: currentViewport.size.width, height: currentViewport.size.height)
                mounter.releaseOffscreen(keeping: visible)
                DisplayBandLayer.discardRetiredSurfaces()
                BandRasterizer.drainSurfacePool()

            default:
                // Direct DisplayRasterizer smoke check on an item band.
                if let entry = controller.preparedEntry(forItemID: "r0") {
                    let rect = CGRect(x: 0, y: 0, width: max(1, entry.size.width), height: min(128, max(1, entry.size.height)))
                    let surface = DisplayRasterizer.rasterize(
                        entry.content, rect: rect, appearance: controller.appearance, scale: 2)
                    #expect(surface != nil, "seed=\(seed) step=\(step): rasterize returned nil for \(rect)")
                }
            }

            // Every mounted sublayer must correspond to an existing item and have finite bounds.
            for case let layer as DisplayItemLayer in (container.sublayers ?? []) {
                guard let id = layer.itemID else {
                    Issue.record("seed=\(seed) step=\(step): mounted DisplayItemLayer has nil itemID")
                    continue
                }
                #expect(controller.index(forItemID: id) != nil, "seed=\(seed) step=\(step): orphaned mounted layer \(id)")
                #expect(
                    layer.placedFrame.width.isFinite && layer.placedFrame.height.isFinite
                        && layer.placedFrame.minY.isFinite,
                    "seed=\(seed) step=\(step): non-finite layer frame \(layer.placedFrame)")
            }
        }

        // Teardown: releasing with an empty offscreen rect must unmount every layer cleanly.
        mounter.releaseOffscreen(keeping: CGRect(x: 0, y: -10_000, width: 1, height: 1))
        #expect((container.sublayers ?? []).isEmpty, "seed=\(seed): leaked sublayers after full releaseOffscreen")
        DisplayBandLayer.discardRetiredSurfaces()
        BandRasterizer.drainSurfacePool()
    }
}
