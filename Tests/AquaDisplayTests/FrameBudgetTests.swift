import CoreGraphics
import Foundation
import QuartzCore
import Testing

@testable import AquaDisplay

/// While the reader scrolls, a frame goes on without an item that takes long, which is shown once it is ready.
@MainActor
struct FrameBudgetTests {
    private struct GatedDrawing: DisplayPreparedItem {
        let gate: Gate
        var size: CGSize { CGSize(width: 40, height: 40) }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) { gate.pass() }
    }

    /// 100 rows, scrolled to one that waits at `gate`.
    private func scrolled(to gate: Gate) async throws -> (DisplayController, FakeDisplayHost) {
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 400)))
        host.deliversFrameTicks = true
        let controller = DisplayController()
        controller.frameShare = 0
        controller.setItems((0..<100).map { GatedItem(id: "\($0)", gate: $0 == 50 ? gate : Gate(isOpen: true)) })
        controller.attach(host)
        try await TestImageHelpers.waitUntil { host.isContentVisible }
        host.isLiveScrolling = true
        host.simulateReaderScroll(to: 2_000, controller: controller)
        return (controller, host)
    }

    private func placeItems(_ controller: DisplayController, _ host: FakeDisplayHost) {
        controller.ensureVisibleItemsReady(
            in: CGRect(x: 0, y: host.viewportTop, width: 300, height: 400), within: controller.frameBudget)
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
        #expect(controller.lateItems.isEmpty && host.placementRequests > requests)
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
            return controller.layout.size(at: 50).height == 90 && controller.lateItems.isEmpty
        }
        #expect(controller.preparedEntry(forItemID: "50")?.key == controller.currentKey(forItemAt: 50))
    }

    @Test func layoutAndDrawingShareOneBudgetPerFrame() async throws {
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 400)))
        let controller = DisplayController()
        controller.attach(host)
        #expect(controller.frameBudget == .unlimited)
        host.isLiveScrolling = true
        let layoutBudget = controller.frameBudget
        let drawingBudget = controller.frameBudget
        #expect(layoutBudget != .unlimited && layoutBudget == drawingBudget)
        try await TestImageHelpers.waitUntil { controller.currentFrameBudget == nil }
        #expect(controller.frameBudget != .unlimited)
    }

    @Test func aBandThatTakesLongIsShownLater() async throws {
        let gate = Gate()
        let band = DisplayBandLayer()
        band.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        band.invalidate()
        let raster = BandRaster(
            content: GatedDrawing(gate: gate), appearance: .testAppearance, rect: band.frame, scale: 1,
            colorSpace: DisplayRasterizer.defaultColorSpace)
        RasterQueue.shared.draw([(band, raster)], within: .seconds(0))
        #expect(!band.isCurrent && band.isLate)
        gate.open()
        try await TestImageHelpers.waitUntil { band.isCurrent }
        #expect(band.contents != nil && gate.runs == 1)
    }
}
