import CoreGraphics
import Dispatch
import Foundation
import QuartzCore
import Synchronization
import Testing

@testable import AquaCanvas

private struct GatedItem: CanvasItem {
    final class Gate: @unchecked Sendable {
        let started = Mutex<Bool>(false)
        let release = DispatchSemaphore(value: 0)
    }

    final class Counter: Sendable {
        let value = Mutex<Int>(0)
    }

    let id: String
    let gate: Gate?
    let runs: Counter

    func isContentEqual(to other: any CanvasItem) -> Bool {
        (other as? GatedItem)?.id == id
    }

    func estimatedHeight(width: CGFloat, style: TextStyle) -> CGFloat { 40 }

    func prepare(width: CGFloat, style: TextStyle, previous: (any CanvasPreparedItem)?)
        -> any CanvasPreparedItem
    {
        let count = runs.value.withLock {
            $0 += 1
            return $0
        }
        if count == 1, let gate {
            gate.started.withLock { $0 = true }
            gate.release.wait()
        }
        return EmptyPreparedItem(height: 40)
    }
}

@MainActor
struct LayoutQueueAndRenderTests {

    @Test func layoutQueueDeduplicatesIdenticalJobAndRunsNewWidth() async throws {
        let style = TextStyle.current()
        let delivered = Mutex<[LayoutKey]>([])
        let queue = LayoutQueue(concurrency: 2) { result, _ in
            if case .prepared(let entry) = result {
                delivered.withLock { $0.append(entry.key) }
            }
        }
        let gate = GatedItem.Gate()
        let runs = GatedItem.Counter()
        let item = GatedItem(id: "r1", gate: gate, runs: runs)
        let key1 = LayoutKey(contentVersion: 0, width: 400, styleVersion: style.version)
        let key2 = LayoutKey(contentVersion: 0, width: 320, styleVersion: style.version)
        let job1 = LayoutQueue.Job(
            id: "prepare|r1", work: .prepare(.init(item: item, key: key1, style: style)),
            priority: 0)
        let job2 = LayoutQueue.Job(
            id: "prepare|r1", work: .prepare(.init(item: item, key: key2, style: style)),
            priority: 0)

        await queue.submit(urgent: [job1], generation: 1, replacingUrgent: true)
        for _ in 0..<100 where !gate.started.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        await queue.submit(urgent: [job1], generation: 1, replacingUrgent: false)
        await queue.submit(urgent: [job2], generation: 2, replacingUrgent: false)
        gate.release.signal()

        for _ in 0..<80 where delivered.withLock({ $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let keys = delivered.withLock { $0 }
        #expect(keys == [key1, key2])
        #expect(runs.value.withLock { $0 } == 2)
    }

    @Test func pausedBackfillWaitsUntilResumedWhileUrgentRuns() async throws {
        let style = TextStyle.current()
        let urgentDelivered = Mutex<Int>(0)
        let backfillDelivered = Mutex<Int>(0)
        let queue = LayoutQueue(concurrency: 2) { _, isBackfill in
            if isBackfill {
                backfillDelivered.withLock { $0 += 1 }
            } else {
                urgentDelivered.withLock { $0 += 1 }
            }
        }
        queue.setBackfillPaused(true)
        let backItem = TestTextItem(id: "b1", text: "Backfill content")
        let urgItem = TestTextItem(id: "u1", text: "Urgent content")
        let key = LayoutKey(contentVersion: 0, width: 400, styleVersion: style.version)
        await queue.setBackfill([
            LayoutQueue.Job(
                id: "prepare|b1", work: .prepare(.init(item: backItem, key: key, style: style)),
                priority: 100)
        ])
        await queue.submit(
            urgent: [
                LayoutQueue.Job(
                    id: "prepare|u1", work: .prepare(.init(item: urgItem, key: key, style: style)),
                    priority: 0)
            ], generation: 1, replacingUrgent: true)

        for _ in 0..<50 where urgentDelivered.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(urgentDelivered.withLock { $0 } == 1)
        #expect(backfillDelivered.withLock { $0 } == 0)

        queue.setBackfillPaused(false)
        await queue.resumeBackfillIfNeeded()
        for _ in 0..<50 where backfillDelivered.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(backfillDelivered.withLock { $0 } == 1)
    }
}

private struct TopRowFill: CanvasPreparedItem {
    let height: CGFloat
    func draw(
        in context: CGContext, clip: CGRect, palette: TextPalette, drawsScrollableRegion: Bool
    ) {
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 4))
    }
}

@MainActor
struct BandPlacementTests {
    // Pooled surfaces are rounded up to size buckets, so a band's bitmap is often taller than the band:
    // its top-left corner must sit at the band's top-left corner or the band's first rows are clipped.
    @Test func aBitmapTallerThanItsBandShowsFromItsTopRow() throws {
        let rect = CGRect(x: 0, y: 0, width: 40, height: 37)
        let bitmap = try #require(
            BandRasterizer.bitmap(
                BandRaster(
                    content: TopRowFill(height: 37), palette: .fallback,
                    drawsScrollableRegion: true, rect: rect,
                    scale: 1, colorSpace: CanvasItemLayer.colorSpace)))
        #expect(bitmap.surface.height > 37)
        let band = CanvasBandLayer()
        band.frame = rect
        band.show(bitmap, generation: band.generation)
        let root = CALayer()
        #if os(macOS)
            root.isGeometryFlipped = true
        #endif
        root.frame = rect
        root.addSublayer(band)
        let context = try #require(
            CGContext(
                data: nil, width: 40, height: 37, bitsPerComponent: 8, bytesPerRow: 160,
                space: CanvasItemLayer.colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        root.render(in: context)
        let pixels = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
        // CGContext rows run bottom-up in memory: the band's top row is the last row.
        let topRow = (37 - 1) * 160
        #expect(pixels[topRow] > 200, "top row red \(pixels[topRow]), bottom-row red \(pixels[0])")
    }
}
