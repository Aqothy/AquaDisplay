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
}

@MainActor
private func eventually(within timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return true
}
