import AquaText
import CoreGraphics
import Foundation
import QuartzCore
import Synchronization
import Testing

@testable import AquaDisplay

/// What the slots of real rows show and load, placed by the mounter as the hosts place them.
@MainActor
struct ImageLoadingTests {
    /// Makes images of the size a decoder would, from sources whose size it is told.
    final class SourceProvider: DisplayImageProvider {
        struct Load { let request: DisplayImageRequest, priority: DisplayImagePriority }

        let sources: [DisplayImageKey: CGSize]
        /// Whether it has all images in memory.
        let isCache: Bool
        let loads = Mutex<[Load]>([])

        init(_ sources: [DisplayImageKey: CGSize], isCache: Bool = false) {
            self.sources = sources
            self.isCache = isCache
        }

        func cachedImage(for request: DisplayImageRequest) -> CGImage? {
            isCache ? sources[request.key].flatMap { try? TestImageHelpers.decoded(from: $0, for: request) } : nil
        }

        func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage? {
            loads.withLock { $0.append(Load(request: request, priority: priority)) }
            return sources[request.key].flatMap { try? TestImageHelpers.decoded(from: $0, for: request) }
        }

        func count(_ key: DisplayImageKey) -> Int { loads.withLock { $0.count { $0.request.key == key } } }
    }

    /// Pictures of one height under each other.
    struct Album: DisplayItem, Equatable {
        let id: String
        let keys: [DisplayImageKey]
        var rowHeight: CGFloat = 100
        var contentMode = DisplayImageContentMode.aspectFill
        var failureColor: TextColor?

        func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
            CGSize(width: constraint.width, height: CGFloat(keys.count) * rowHeight)
        }

        func prepare(
            for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
        ) -> any DisplayPreparedItem {
            Prepared(
                size: estimatedSize(for: constraint, context: context),
                slots: keys.enumerated().map { index, key in
                    DisplayImageSlot(
                        id: "\(index)",
                        frame: CGRect(x: 0, y: CGFloat(index) * rowHeight, width: constraint.width, height: rowHeight),
                        source: .key(key), contentMode: contentMode, failureColor: failureColor)
                })
        }

        struct Prepared: ImagePreparedItem {
            let size: CGSize
            let slots: [DisplayImageSlot]
            func imageSlots() -> [DisplayImageSlot] { slots }
            func paintedBounds(in itemSize: CGSize) -> CGRect { .zero }
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
        }
    }

    /// A list of `items` in a view 100 points wide and 300 high, at 2x.
    @MainActor
    final class List {
        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 100, height: 300)))
        let container = CALayer()
        let mounter: DisplayItemMounter

        init(_ items: [any DisplayItem], _ provider: any DisplayImageProvider) async throws {
            mounter = DisplayItemMounter(container: container)
            mounter.setImageProvider(provider)
            controller.attach(host)
            controller.setItems(items)
            try await TestImageHelpers.waitUntil { [host] in host.isContentVisible }
        }

        func place(at top: CGFloat = 0) {
            let visible = CGRect(x: 0, y: top, width: 100, height: 300)
            host.viewportTop = top
            controller.ensureVisibleItemsReady(in: visible.insetBy(dx: 0, dy: -1200))
            mounter.place(
                controller, visible: visible, documentWidth: 100, appearance: .testAppearance, scale: 2,
                showsContent: true)
        }

        func images(in itemID: String) -> [DisplayImageLayer] {
            (container.sublayers ?? []).compactMap { $0 as? DisplayItemLayer }.first { $0.itemID == itemID }?
                .sublayers?.compactMap { $0 as? DisplayImageLayer } ?? []
        }
    }

    @Test func fillingASlotThatWasFittedLoadsTheSharperImage() async throws {
        let provider = SourceProvider(["wide": CGSize(width: 2000, height: 500)])
        let list = try await List([Album(id: "a", keys: ["wide"], contentMode: .aspectFit)], provider)
        list.place()
        try await TestImageHelpers.waitUntil(timeout: .seconds(10)) {
            list.images(in: "a").first?.currentCGImage?.height == 50
        }
        list.controller.updateItems([(0, Album(id: "a", keys: ["wide"], contentMode: .aspectFill))])
        list.place()
        try await TestImageHelpers.waitUntil(timeout: .seconds(10)) {
            list.images(in: "a").first?.currentCGImage?.height == 200
        }
    }

    @Test func aPrefetchedImageSmallerThanItsSlotIsNotLoadedAgain() async throws {
        let provider = SourceProvider(["small": CGSize(width: 40, height: 40)])
        let above = Album(id: "above", keys: Array(repeating: "missing", count: 9))
        let list = try await List([above, Album(id: "a", keys: ["small"])], provider)
        list.place()
        try await TestImageHelpers.waitUntil(timeout: .seconds(10)) {
            provider.count("small") == 1 && list.mounter.imageHost.loads.isEmpty
        }
        list.place(at: 600)
        #expect(list.images(in: "a").first?.currentCGImage != nil)
        #expect(provider.count("small") == 1)
    }

    /// The app hears of the proportions of each image, also of those still below the view, which then have their height
    /// before the reader gets there.
    @Test(arguments: [false, true])
    func rowsTakeTheProportionsOfTheirImages(isCached: Bool) async throws {
        let sizes = [CGSize(width: 400, height: 100), CGSize(width: 300, height: 600), CGSize(width: 90, height: 90)]
        let keys = (0..<12).map { DisplayImageKey("\($0)") }
        let sources = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($1, sizes[$0 % 3]) })
        let provider = SourceProvider(sources, isCache: isCached)
        func row(_ key: DisplayImageKey, _ ratio: CGFloat) -> ImageItem {
            ImageItem(id: key.rawValue, key: key, aspectRatio: ratio)
        }
        let list = try await List(keys.map { row($0, 4 / 3) }, provider)
        list.controller.onImageLoad = { [controller = list.controller] key, size in
            guard let index = controller.index(forItemID: key.rawValue) else { return }
            controller.updateItems([(index, row(key, size.width / size.height))])
        }
        list.place()
        try await TestImageHelpers.waitUntil(timeout: .seconds(10)) {
            list.place()
            return (0..<6).allSatisfy { index in
                abs(list.controller.layout.size(at: index).height - 100 * sizes[index % 3].height / sizes[index % 3].width) <= 1
            }
        }
        #expect(provider.loads.withLock { $0.map(\.request.key).count } < 2 * keys.count, "no image is loaded again and again")
    }

    @Test func aCroppedSlotAsksForEnoughPixelsToFillIt() {
        let slot = DisplayImageSlot(
            id: "s", frame: CGRect(x: 0, y: 0, width: 100, height: 60), source: .key("k"),
            contentsRect: CGRect(x: 0.5, y: 0, width: 0.25, height: 0.5))
        #expect(
            DisplayImageRequest(key: "k", slot: slot, scale: 2).targetPixelSize == CGSize(width: 800, height: 240))
    }

    @Test func aTallRowLoadsAndHoldsOnlyTheImagesNearTheView() async throws {
        let keys = (0..<200).map { DisplayImageKey("k\($0)") }
        let provider = SourceProvider(
            Dictionary(uniqueKeysWithValues: keys.map { ($0, CGSize(width: 400, height: 400)) }))
        let list = try await List([Album(id: "a", keys: keys)], provider)
        list.place()
        try await TestImageHelpers.waitUntil(timeout: .seconds(10)) {
            list.images(in: "a").prefix(3).allSatisfy { $0.currentCGImage != nil }
        }
        #expect(list.images(in: "a").count < 20)
        let inView = provider.loads.withLock { $0.filter { $0.priority == .visible }.map(\.request.key) }
        #expect(Set(inView) == ["k0", "k1", "k2"])

        list.place(at: 10_000)
        try await TestImageHelpers.waitUntil(timeout: .seconds(10)) {
            list.images(in: "a").contains { $0.frame.minY == 10_100 && $0.currentCGImage != nil }
        }
        #expect(list.images(in: "a").count < 20)
        #expect(provider.loads.withLock { $0.count } < 40)
    }

    /// Decoding keeps its thread busy. Text is laid out and drawn on the threads all of Swift's tasks share.
    @Test func busyLoadsLeaveTheSharedThreadsFree() async throws {
        final class BusyProvider: DisplayImageProvider {
            let running = Atomic(0)
            let mayEnd = Atomic(false)
            let deadline = ContinuousClock.now + .seconds(10)
            func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage? {
                running.add(1, ordering: .relaxed)
                while !mayEnd.load(ordering: .relaxed), ContinuousClock.now < deadline { usleep(1000) }
                return nil
            }
        }
        let provider = BusyProvider()
        defer { provider.mayEnd.store(true, ordering: .relaxed) }
        let keys = (0..<100).map { DisplayImageKey("k\($0)") }
        let list = try await List([Album(id: "a", keys: keys, rowHeight: 3)], provider)
        list.place()
        try await TestImageHelpers.waitUntil(timeout: .seconds(10)) { provider.running.load(ordering: .relaxed) >= 2 }
        try await Task.sleep(for: .milliseconds(50))
        let others = Atomic(0)
        for _ in 0..<4 { Task.detached(priority: .userInitiated) { others.add(1, ordering: .relaxed) } }
        for _ in 0..<400 where others.load(ordering: .relaxed) < 4 { usleep(5000) }
        #expect(others.load(ordering: .relaxed) == 4)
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

    /// While the width changes or the reader jumps far, nothing new is loaded ahead, and what is being loaded goes on.
    @Test(arguments: [true, false])
    func resizingAndJumpingLeaveTheLoadsAheadAlone(resizes: Bool) async throws {
        let list = try await List(
            (0..<100).map { ImageItem(id: "i\($0)", key: DisplayImageKey("k\($0)"), aspectRatio: 1) }, HeldProvider())
        defer { list.mounter.imageHost.tearDown() }
        var ahead: Set<DisplayImageRequest> {
            Set(list.mounter.imageHost.loads.values.filter { $0.prefetchDistance != nil }.map(\.request))
        }
        list.place()
        let before = ahead
        #expect(!before.isEmpty)
        list.host.deliversFrameTicks = true
        if resizes {
            list.host.inLiveResize = true
            list.host.viewport = DisplayViewport(size: CGSize(width: 140, height: 300))
            list.controller.viewportDidChange()
            list.place()
        } else {
            list.host.viewportTop = 5000
            list.controller.viewportDidChange()
            #expect(list.controller.drawsOnlyVisible)
            list.place(at: 5000)
        }
        #expect(ahead == before)
        list.host.inLiveResize = false
        list.controller.liveResizeDidEnd()
        while list.controller.drawsOnlyVisible { list.controller.frameDidTick() }
        list.place(at: list.host.viewportTop)
        #expect(!ahead.isEmpty && ahead != before)
    }

    @Test func imagesScrolledPastAreForgotten() async throws {
        final class Cached: DisplayImageProvider {
            let image: CGImage
            init(_ image: CGImage) { self.image = image }
            @MainActor func cachedImage(for request: DisplayImageRequest) -> CGImage? { image }
        }
        let list = try await List(
            (0..<600).map { ImageItem(id: "i\($0)", key: DisplayImageKey("k\($0)"), aspectRatio: 1) },
            Cached(try TestImageHelpers.makeSolidImage(width: 20, height: 20)))
        for row in stride(from: 0, to: 600, by: 3) {
            list.place(at: CGFloat(row) * 100)
            DisplayImageLayer.discardRetiredImages()
            // They are let go of on another thread, which can be late on a busy machine.
            try await TestImageHelpers.waitUntil(timeout: .seconds(10)) {
                list.mounter.imageHost.liveImages.values.count { $0.image != nil } < 100
            }
        }
        #expect(list.mounter.imageHost.liveImages.count < 300)
    }

    /// An image that failed out of view is tried again in view, and one in view when the app asks.
    @Test func failedImagesAreTriedAgainInViewAndWhenAsked() async throws {
        let provider = HeldProvider()
        let list = try await List([Album(id: "a", keys: ["a", "b", "c", "d", "e"])], provider)
        func failAll() async throws {
            try await TestImageHelpers.waitUntil(timeout: .seconds(10)) {
                for id in provider.running.withLock({ Array($0.keys) }) { provider.finish(id, with: nil) }
                return list.mounter.imageHost.loads.isEmpty
            }
        }
        list.place()
        try await failAll()
        list.place()
        #expect(list.mounter.imageHost.loads.isEmpty)

        list.place(at: 200)
        #expect(Set(list.mounter.imageHost.loads.keys.map(\.key)) == ["d", "e"])
        try await failAll()

        let requests = list.host.placementRequests
        list.controller.reloadFailedImages()
        #expect(list.host.placementRequests == requests + 1)
        list.place(at: 200)
        #expect(Set(list.mounter.imageHost.loads.keys.map(\.key)) == ["a", "b", "c", "d", "e"])
        #expect(list.images(in: "a").allSatisfy { $0.state == .placeholder })
    }

    /// Runs every load until the test ends it.
    private final class HeldProvider: DisplayImageProvider {
        struct Load { let request: DisplayImageRequest, end: CheckedContinuation<CGImage?, Never> }

        let running = Mutex<[Int: Load]>([:])
        private let count = Atomic(0)

        func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage? {
            let id = count.add(1, ordering: .relaxed).newValue
            return await withTaskCancellationHandler {
                await withCheckedContinuation { end in
                    running.withLock { $0[id] = Load(request: request, end: end) }
                    if Task.isCancelled { finish(id, with: nil) }
                }
            } onCancel: {
                finish(id, with: nil)
            }
        }

        func finish(_ id: Int, with image: CGImage?) {
            running.withLock { $0.removeValue(forKey: id) }?.end.resume(returning: image)
        }
    }

    /// Scrolls, edits, memory warnings, and loads that end in any order leave only wanted loads, and every slot
    /// with its own image.
    @Test(arguments: 0..<UInt64(15 * fuzzScale))
    func randomHistoriesLoadWhatTheSlotsNearTheViewWant(seed: UInt64) async throws {
        var rng = TestRNG(seed: 0x1111_A6E5 ^ seed)
        func album(_ id: Int) -> Album {
            // Few keys, so that slots share them. Those with a "b" can't be loaded until the network is back.
            let keys = (0..<rng.pick([1, 1, 3, 40])).map { _ in
                DisplayImageKey("\(rng.chance(15) ? "b" : "k")\(rng.int(in: 0..<60))")
            }
            return Album(
                id: "a\(id)", keys: keys, rowHeight: rng.pick([40, 100, 250]),
                contentMode: rng.pick([.aspectFill, .aspectFit, .center]))
        }
        var provider = HeldProvider()
        var images: [ObjectIdentifier: DisplayImageKey] = [:]
        var made: [CGImage] = []
        var isNetworkBack = false
        func finishOne() throws {
            guard let (id, load) = provider.running.withLock({ $0.min { $0.key < $1.key } }) else { return }
            guard isNetworkBack || !load.request.key.rawValue.hasPrefix("b") else {
                return provider.finish(id, with: nil)
            }
            let image = try TestImageHelpers.decoded(from: CGSize(width: 90, height: 60), for: load.request)
            made.append(image)
            images[ObjectIdentifier(image)] = load.request.key
            provider.finish(id, with: image)
        }
        let list = try await List((0..<12).map(album), provider)
        var top: CGFloat = 0
        for step in 0..<60 {
            let count = list.controller.items.count
            switch rng.int(in: 0..<10) {
            case 0..<4: top += CGFloat(rng.int(in: -900..<1200))
            case 4: list.controller.updateItems([(rng.int(in: 0..<count), album(rng.int(in: 100..<200) + step * 1000))])
            case 5: list.controller.replaceItems(0..<rng.int(in: 0..<2), with: [album(200 + step * 1000)])
            case 6 where rng.chance(30):
                list.mounter.releaseOffscreen(keeping: CGRect(x: 0, y: top, width: 100, height: 300))
            case 6 where rng.chance(20):
                provider = HeldProvider()
                list.mounter.setImageProvider(provider)
            case 6: list.controller.reloadFailedImages()
            default: for _ in 0..<rng.int(in: 1..<6) { try finishOne() }
            }
            top = max(0, min(list.controller.layout.totalHeight - 300, top))
            let host = list.mounter.imageHost
            let before = host.loads.filter { $0.value.task != nil }
            list.place(at: top)
            for load in host.loads.values {
                #expect(load.demand != nil)
                #expect(load.layers.allSatisfy { $0.load === load })
            }
            // Those that left the view while they ran may be more, but then no others start.
            let offscreen = host.loads.values.filter { $0.task != nil && $0.priority != .visible }
            #expect(
                offscreen.count <= DisplayImageHost.maxConcurrentOffscreenLoads
                    || offscreen.allSatisfy { before[$0.request] === $0 })
            for item in list.controller.items {
                for layer in list.images(in: item.id) {
                    let y = layer.frame.minY + (layer.superlayer?.frame.minY ?? 0)
                    let isInView = y < top + 300 && y + layer.frame.height > top
                    #expect((layer.distance < 0) == isInView)
                    guard isInView else { continue }
                    // Those in view load from top to bottom.
                    #expect(abs(layer.distance - (y - top - 300)) < 0.01)
                    switch layer.state {
                    case .placeholder: #expect(layer.load?.task != nil)
                    case .failed(let asset): #expect(asset.key.rawValue.hasPrefix("b"))
                    case .loaded(let asset):
                        #expect(layer.slot?.source == .key(asset.key))
                        #expect(layer.image.flatMap { images[ObjectIdentifier($0.cgImage)] } == asset.key)
                    case .direct: Issue.record("no slot has an image of its own")
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(rng.int(in: 0..<3)))
        }
        func finishAll() async throws {
            try await TestImageHelpers.waitUntil {
                for _ in 0..<20 { try? finishOne() }
                return list.mounter.imageHost.loads.isEmpty
            }
        }
        try await finishAll()
        isNetworkBack = true
        list.controller.reloadFailedImages()
        list.place(at: top)
        try await finishAll()
        // Rows kept just outside the drawn ones load theirs once they are drawn again.
        let shown = list.controller.items.flatMap { list.images(in: $0.id) }.filter { $0.distance < .infinity }
        #expect(!shown.isEmpty && shown.allSatisfy { $0.isShowingImage && $0.load == nil })
        try await TestImageHelpers.waitUntil { provider.running.withLock { $0.isEmpty } }
    }

    /// Against a list of what was used last. A hit is about as sharp as decoding again, and what was just decoded is
    /// always a hit, unless it is too large to keep.
    @Test(arguments: 0..<UInt64(20 * fuzzScale))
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
