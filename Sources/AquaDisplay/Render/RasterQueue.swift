import CoreGraphics
import Foundation
import Synchronization

// Coalesces background band bitmaps into one main-actor drain so AppKit/UIKit don't run a
// full display pass per completed band.
@MainActor
final class RasterQueue {
    static let shared = RasterQueue()

    private struct Job {
        weak var band: DisplayBandLayer?
        let generation: Int
        let raster: BandRaster
        let priority: CGFloat
    }

    private struct Finished: Sendable {
        let token: Int
        let bitmap: BandBitmap?
    }

    private final class Inbox: Sendable {
        let items = Mutex<[Finished]>([])

        func add(_ finished: Finished) async {
            let isFirst = items.withLock { items in
                items.append(finished)
                return items.count == 1
            }
            if isFirst { await RasterQueue.shared.drain() }
        }
    }

    private var waiting: [Int: Job] = [:]
    private var running: [Int: Job] = [:]
    private var nextToken = 0
    private let concurrency = DisplayConfiguration.defaultConcurrency
    private let inbox = Inbox()

    func submit(_ band: DisplayBandLayer, raster: BandRaster, priority: CGFloat) {
        band.pendingGeneration = band.generation
        nextToken += 1
        waiting[nextToken] = Job(
            band: band, generation: band.generation, raster: raster, priority: priority)
        pump()
    }

    /// Draws `bands` before it returns. Those that take longer than `budget` are shown later.
    func draw(_ bands: [(band: DisplayBandLayer, raster: BandRaster)], within budget: FrameBudget) {
        let first = nextToken + 1
        nextToken += bands.count
        for (token, job) in zip(first..., bands) {
            running[token] = Job(band: job.band, generation: job.band.generation, raster: job.raster, priority: 0)
        }
        let finished = budget.map(Array(zip(first..., bands.map(\.raster)))) { token, raster in
            Finished(token: token, bitmap: BandRasterizer.bitmap(raster))
        } late: { [inbox] finished in
            Task { await inbox.add(finished) }
        }
        for (job, result) in zip(bands, finished) where result == nil { job.band.lateGeneration = job.band.generation }
        show(finished.compactMap(\.self))
    }

    private func pump() {
        while running.count < concurrency, let (token, job) = takeNearest() {
            running[token] = job
            let raster = job.raster
            Task.detached(priority: .userInitiated) { [inbox] in
                await inbox.add(Finished(token: token, bitmap: BandRasterizer.bitmap(raster)))
            }
        }
    }

    private func takeNearest() -> (Int, Job)? {
        var stale: [Int] = []
        var bestKey: Int?
        var bestJob: Job?
        for (key, job) in waiting {
            guard let band = job.band, band.generation == job.generation, !band.isCurrent else {
                stale.append(key)
                continue
            }
            if let current = bestJob, let currentKey = bestKey {
                if (job.priority, key) < (current.priority, currentKey) {
                    bestKey = key
                    bestJob = job
                }
            } else {
                bestKey = key
                bestJob = job
            }
        }
        for key in stale { waiting[key] = nil }
        guard let bestKey, let bestJob else { return nil }
        waiting[bestKey] = nil
        return (bestKey, bestJob)
    }

    private func drain() {
        let finished = inbox.items.withLock { items in
            defer { items.removeAll(keepingCapacity: true) }
            return items
        }
        show(finished)
        pump()
    }

    private func show(_ finished: [Finished]) {
        var dropped: [BandBitmap] = []
        for item in finished {
            guard let job = running.removeValue(forKey: item.token), let band = job.band,
                band.wants(job.generation)
            else {
                if let bitmap = item.bitmap { dropped.append(bitmap) }
                continue
            }
            band.show(item.bitmap, generation: job.generation)
        }
        BandRasterizer.recycleOffMain(consume dropped)
    }
}
