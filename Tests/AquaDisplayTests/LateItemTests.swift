import CoreGraphics
import Testing

@testable import AquaDisplay

/// A scroll goes on without an item that takes long, which is shown once it is laid out.
@MainActor
struct LateItemTests {
    /// 100 rows, scrolled to one that waits at `gate`.
    private func scrolled(to gate: Gate) async throws -> (DisplayController, FakeDisplayHost) {
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 400)))
        host.deliversFrameTicks = true
        let controller = DisplayController()
        controller.longestWait = 0
        controller.setItems((0..<100).map { GatedItem(id: "\($0)", gate: $0 == 50 ? gate : Gate(isOpen: true)) })
        controller.attach(host)
        try await TestImageHelpers.waitUntil { host.isContentVisible }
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
}
