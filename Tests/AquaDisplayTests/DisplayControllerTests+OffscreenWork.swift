import CoreGraphics
import Foundation
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

/// Which items are prepared before they come into view, when, and what is kept of them.
extension DisplayControllerTests {
    /// Sixty rows and what comes after them, shown and laid out as far as they are near the view.
    func shownController(rows: Int, then others: [any DisplayItem] = []) async throws -> (DisplayController, FakeDisplayHost) {
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .default))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 400)))
        controller.setItems((0..<rows).map { TestTextItem(id: "r\($0)", text: "Row \($0)") } + others)
        controller.attach(host)
        #expect(host.isContentVisible)
        return (controller, host)
    }

    /// The next width would leave anything else behind.
    @Test func aWidthChangeLaysOutOnlyWhatShowsUntilTheViewRests() async throws {
        let (controller, host) = try await shownController(rows: 100)
        try await TestImageHelpers.waitUntil { controller.isIdle }
        func laidOut() -> [Int] {
            controller.items.indices.filter { controller.preparedEntry(forItemAt: $0)?.key == controller.currentKey(forItemAt: $0) }
        }
        let near = laidOut().count
        for width in [500, 450, 480] as [CGFloat] {
            host.viewport?.size.width = width
            controller.viewportDidChange()
            #expect(controller.drawsOnlyVisible)
            #expect(laidOut() == controller.layout.indices(overlapping: CGRect(x: 0, y: 0, width: width, height: 400)))
        }
        try await TestImageHelpers.waitUntil { controller.isIdle }
        #expect(laidOut().count == near)
        // Of another height, all that was laid out still is.
        host.viewport?.size.height = 300
        controller.viewportDidChange()
        #expect(!controller.drawsOnlyVisible && laidOut().count == near)
    }

    func placeholders(_ count: Int, estimated: CGFloat = 30) -> [any DisplayItem] {
        (0..<count).map { i in
            LazyPlaceholderItem(
                id: "p\(i)", groupID: "g\(i)", sourceText: "src",
                expandedParts: [String(repeating: "word ", count: 10)], estimated: estimated)
        }
    }

    /// Rows that were laid out for a theme are laid out again for the next one, also while a finger is down.
    @Test func aThemeChangeLaysOutWhatIsNearAgain() async throws {
        let far = Gate(isOpen: true)
        let (controller, host) = try await shownController(
            rows: 5, then: [GatedItem(id: "spacer", height: 1200), GatedItem(id: "far", height: 50, gate: far)])
        try await TestImageHelpers.waitUntil { controller.isIdle }
        #expect(far.runs == 1)
        host.isLiveScrolling = true
        controller.setTheme(nil, version: controller.appearance.themeVersion + 1)
        try await TestImageHelpers.waitUntil { controller.isIdle }
        #expect(far.runs == 2 && controller.measuredItemSizes["far"] != nil)
    }

    @Test func itemsAddedWhileOthersAreLaidOutAreToo() async throws {
        let gate = Gate()
        let (controller, host) = try await shownController(
            rows: 5, then: [GatedItem(id: "spacer", height: 1200), GatedItem(id: "slow", height: 50, gate: gate)])
        try await TestImageHelpers.waitUntil { gate.runs == 1 }
        controller.replaceItems(7..<7, with: [GatedItem(id: "late", height: 50)])
        gate.open()
        try await TestImageHelpers.waitUntil { controller.isIdle }
        #expect(controller.measuredItemSizes["late"] != nil && gate.runs == 1)
        controller.detach(host)
    }

    @Test(arguments: ["update", "update to sized placeholder", "set"])
    func anOffscreenItemThatChangesIsPreparedAgain(entryPoint: String) async throws {
        let (controller, host) = try await shownController(
            rows: 5, then: [GatedItem(id: "spacer", height: 1200), GatedItem(id: "far", height: 50)])
        try await TestImageHelpers.waitUntil { controller.isIdle }

        let taller = GatedItem(id: "far", height: 90)
        let size = CGSize(width: 600, height: 400)
        switch entryPoint {
        case "update": controller.updateItems([(index: 6, item: taller)])
        case "update to sized placeholder":
            let placeholder = LazyPlaceholderItem(
                id: "far", groupID: "far", sourceText: "src", expandedParts: ["x"], estimated: 400)
            controller.updateItems([(index: 6, item: placeholder)], sizes: ["far": size])
        default: controller.setItems(controller.items.dropLast() + [taller])
        }
        let done: @MainActor @Sendable () -> Bool = {
            entryPoint == "update to sized placeholder"
                ? !controller.items.contains { $0 is LazyPlaceholderItem }
                : controller.measuredItemSizes["far"]?.height == 90
        }
        try await TestImageHelpers.waitUntil(done)
        controller.detach(host)
    }

    /// Placeholders near the view are expanded, also those that come near as others shrink. The rest once scrolled to.
    @Test func placeholdersExpandNearTheView() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 400)))
        var items: [any DisplayItem] = (0..<5).map { TestTextItem(id: "t\($0)", text: "Visible \($0)") }
        // They get shorter, from 250 points to about 20.
        for i in 0..<8 {
            items.append(
                LazyPlaceholderItem(
                    id: "near\(i)", groupID: "gnear\(i)", sourceText: "near \(i)",
                    expandedParts: ["Short \(i)"], estimated: 250))
        }
        items.append(GatedItem(id: "farSpacer", height: 6000))
        items.append(
            LazyPlaceholderItem(
                id: "far0", groupID: "gfar0", sourceText: "far 0",
                expandedParts: ["Far expanded"], estimated: 200))

        controller.setItems(items)
        controller.attach(host)
        try await TestImageHelpers.waitUntil { controller.isIdle }
        #expect(controller.items.filter { $0 is LazyPlaceholderItem }.map(\.id) == ["far0"])

        // Scrolling near the far placeholder expands it cleanly.
        host.simulateReaderScroll(to: 5200, controller: controller)
        try await TestImageHelpers.waitUntil { controller.isIdle }
        #expect(!controller.items.contains { $0 is LazyPlaceholderItem })
    }

    /// Only what is near the view and the ends of the selection stay when the layouts take too much memory.
    @Test func farLayoutsAreDroppedWhenTheyTakeTooMuch() async throws {
        struct Large: DisplayPreparedItem {
            let size = CGSize(width: 600, height: 400)
            let retainedBytes = PreparedCache.byteBudget / 20
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
        }
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false, scrollBehavior: .default))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 400)))
        controller.attach(host)
        controller.setItems((0..<30).map { TestTextItem(id: "\($0)", text: "Row") })
        controller.setSelection(
            DisplaySelection(anchor: TextPosition(itemID: "12", offset: 0), focus: TextPosition(itemID: "15", offset: 1)))
        for index in 0..<21 {
            #expect(controller.preparedCount == index)
            controller.storePreparedItem(
                PreparedEntry(itemID: "\(index)", key: controller.currentKey(forItemAt: index), content: Large()))
        }
        let around = CGRect(x: 0, y: 0, width: 600, height: host.viewportTop + 1_600)
        let near = controller.layout.indices(overlapping: around).map { "\($0)" }
        #expect(controller.preparedCache.entries.keys.sorted() == (near + ["12", "15"]).sorted())
        controller.detach(host)
    }

    /// Hundreds of screens take a while to lay out. The list waits for them.
    @Test func aHugeMessageIsNeverEmpty() async throws {
        struct Row: DisplayItem {
            let id: String
            var guess: CGFloat = 100
            var height: CGFloat = 120
            func isContentEqual(to other: any DisplayItem) -> Bool { (other as? Row)?.id == id }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: guess)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem {
                EmptyPreparedItem(width: constraint.width, height: height)
            }
        }
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .default))
        controller.setItems(
            (0..<80).map { Row(id: "\($0)") } + [Row(id: "huge", guess: 60_000, height: 80_000)] + (81..<160).map { Row(id: "\($0)") })
        let rig = HostRig(controller: controller, size: CGSize(width: 400, height: 500))
        #expect(await rig.settle() == nil)
        rig.scroll(to: controller.layout.frame(forItemAt: 80).midY)
        #expect(controller.preparedCache["huge"] != nil)
        #expect(rig.shownItemFrames.map(\.id) == ["huge"])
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

    @Test func aViewAttachedBeforeItHasASizeLaysOutWhatIsNear() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)),
            appearance: .testAppearance)
        let hostA = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 300)))
        let items: [any DisplayItem] = (0..<80).map { TestTextItem(id: "r\($0)", text: "Row \($0)") }
        controller.setItems(items)
        controller.attach(hostA)
        #expect(hostA.isContentVisible)

        // Jump, collapse hostA's viewport to nil, and detach.
        controller.jumpToEnd()
        hostA.viewport = nil
        controller.detach(hostA)

        // Re-attach a new host whose viewport is initially nil (pre-layout), then assign the same width.
        let hostB = FakeDisplayHost(viewport: nil)
        controller.attach(hostB)
        hostB.viewport = DisplayViewport(size: CGSize(width: 400, height: 300))
        controller.viewportDidChange()
        try await TestImageHelpers.waitUntil { controller.isIdle }
        #expect(controller.measuredItemSizes["r79"] != nil)
        #expect(controller.measuredItemSizes["r50"] != nil)
    }

    @Test func aViewTooNarrowForItsPaddingShowsNothing() {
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
        #expect(!host.isContentVisible)
    }
}
