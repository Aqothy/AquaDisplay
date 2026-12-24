import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay

struct ImageLoadingTests {
    @Test func aCroppedSlotAsksForEnoughPixelsToFillIt() {
        let slot = DisplayImageSlot(
            id: "s", frame: CGRect(x: 0, y: 0, width: 100, height: 60), source: .key("k"),
            contentsRect: CGRect(x: 0.5, y: 0, width: 0.25, height: 0.5))
        #expect(
            DisplayImageRequest(key: "k", slot: slot, scale: 2).targetPixelSize == CGSize(width: 800, height: 240))
    }

    /// A picture far longer than its slot is decoded smaller than the slot, so its size alone never says it is enough.
    @Test func aThumbnailOfALongScreenshotStaysCachedBesideItsLargeView() throws {
        let cache = DisplayImageCache()
        let large = DisplayImageRequest(
            key: "s", targetPixelSize: CGSize(width: 1290, height: 2796), scale: 3, contentMode: .aspectFit)
        let thumbnail = DisplayImageRequest(key: "s", targetPixelSize: CGSize(width: 400, height: 400), scale: 3)
        cache.insert(try TestImageHelpers.makeSolidImage(width: 280, height: 2796), for: large)
        cache.insert(try TestImageHelpers.makeSolidImage(width: 160, height: 1600), for: thumbnail)
        #expect(cache.image(for: thumbnail) != nil)
        #expect(cache.image(for: large)?.height == 2796)
    }

    nonisolated private static let scale = max(
        1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)

    /// Against a list of what was used last. A hit is about as sharp as decoding again, and what was just decoded is
    /// always a hit, unless it is too large to keep.
    @Test(arguments: 0..<UInt64(20 * scale))
    nonisolated func randomUseMatchesASimpleCache(seed: UInt64) throws {
        struct Entry { let key: DisplayImageKey, image: CGImage }
        var rng = TestRNG(seed: 0xCAC4_E000 ^ seed)
        let sources = (0..<12).map { _ in
            CGSize(width: rng.pick([20, 100, 400, 900]), height: rng.pick([20, 100, 400, 900]))
        }
        var budget = 1_500_000
        let cache = DisplayImageCache(maxBytes: budget)
        // Last used first.
        var model: [Entry] = []
        func trim() {
            while model.reduce(0, { $0 + DisplayImageCache.byteCost(of: $1.image) }) > budget { model.removeLast() }
        }
        for _ in 0..<300 {
            let index = rng.int(in: 0..<sources.count)
            let key = DisplayImageKey("\(index)")
            switch rng.int(in: 0..<20) {
            case 0:
                cache.removeImage(for: key)
                model.removeAll { $0.key == key }
            case 1:
                budget = rng.pick([400_000, 1_500_000, 6_000_000])
                cache.maxBytes = budget
                trim()
            default:
                let request = DisplayImageRequest(
                    key: key,
                    targetPixelSize: CGSize(
                        width: rng.pick([30, 90, 200, 500]), height: rng.pick([30, 90, 200, 500])),
                    scale: 2, contentMode: rng.pick([.aspectFill, .aspectFit, .fill, .center]))
                let fresh = try TestImageHelpers.decoded(from: sources[index], for: request)
                let known = model.firstIndex { $0.key == key }
                if let hit = cache.image(for: request) {
                    #expect(hit === known.map { model[$0].image })
                    #expect(Double(max(hit.width, hit.height)) >= 0.84 * Double(max(fresh.width, fresh.height)) - 1)
                    if let known { model.insert(model.remove(at: known), at: 0) }
                } else {
                    cache.insert(fresh, for: request)
                    guard DisplayImageCache.byteCost(of: fresh) <= budget else { break }
                    let old = known.map { model.remove(at: $0).image }
                    let kept = old.map { $0.width * $0.height > fresh.width * fresh.height ? $0 : fresh } ?? fresh
                    model.insert(Entry(key: key, image: kept), at: 0)
                    trim()
                    #expect((cache.image(for: request) != nil) == (model.first?.key == key), "decoded for nothing")
                }
            }
            #expect(cache.count == model.count)
            #expect(cache.totalBytes == model.reduce(0) { $0 + DisplayImageCache.byteCost(of: $1.image) })
            #expect(cache.totalBytes <= budget)
        }
    }
}
