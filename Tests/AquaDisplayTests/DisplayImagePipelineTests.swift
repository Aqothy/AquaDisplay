import AquaText
import CoreGraphics
import Foundation
import QuartzCore
import Synchronization
import Testing

@testable import AquaDisplay

@MainActor
struct DisplayImagePipelineTests {
    private final class MockImageProvider: DisplayImageProvider, @unchecked Sendable {
        struct State {
            var cached: [DisplayImageKey: CGImage] = [:]
            var responses: [DisplayImageKey: CGImage?] = [:]
            var loadCount = 0
            var ranOnMainThread = false
            var requestedPriorities: [DisplayImageKey: [DisplayImagePriority]] = [:]
            var updatedPriorities: [(DisplayImageKey, DisplayImagePriority)] = []
            var cancelledKeys: [DisplayImageKey] = []
            var gatedContinuations: [DisplayImageKey: [CheckedContinuation<CGImage?, Never>]] = [:]
            var progressCallbacks: [DisplayImageKey: [@Sendable (CGImage) -> Void]] = [:]
            var gateLoads = false
        }

        let state = Mutex(State())

        @MainActor func cachedImage(for request: DisplayImageRequest) -> CGImage? {
            state.withLock { $0.cached[request.key] }
        }

        func loadImage(
            for request: DisplayImageRequest,
            priority: DisplayImagePriority,
            onProgress: @escaping @Sendable (CGImage) -> Void
        ) async -> CGImage? {
            let shouldGate = state.withLock { st -> Bool in
                if Thread.isMainThread { st.ranOnMainThread = true }
                st.loadCount += 1
                st.requestedPriorities[request.key, default: []].append(priority)
                st.progressCallbacks[request.key, default: []].append(onProgress)
                return st.gateLoads
            }
            if !shouldGate {
                return state.withLock { $0.responses[request.key].flatMap { $0 } }
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let cancelled = state.withLock { st -> Bool in
                        if Task.isCancelled { return true }
                        st.gatedContinuations[request.key, default: []].append(continuation)
                        return false
                    }
                    if cancelled { continuation.resume(returning: nil) }
                }
            } onCancel: {
                let pending = state.withLock { st -> [CheckedContinuation<CGImage?, Never>] in
                    st.cancelledKeys.append(request.key)
                    return st.gatedContinuations.removeValue(forKey: request.key) ?? []
                }
                for continuation in pending { continuation.resume(returning: nil) }
            }
        }

        @MainActor func updatePriority(_ priority: DisplayImagePriority, for request: DisplayImageRequest) {
            state.withLock { $0.updatedPriorities.append((request.key, priority)) }
        }

        func emitProgress(_ image: CGImage, for key: DisplayImageKey, callbackIndex: Int? = nil) {
            let callbacks = state.withLock { $0.progressCallbacks[key] ?? [] }
            if let callbackIndex {
                guard callbacks.indices.contains(callbackIndex) else { return }
                callbacks[callbackIndex](image)
            } else {
                for cb in callbacks { cb(image) }
            }
        }

        func resolve(_ key: DisplayImageKey, with image: CGImage?) {
            let continuations = state.withLock { $0.gatedContinuations.removeValue(forKey: key) ?? [] }
            for continuation in continuations { continuation.resume(returning: image) }
        }
    }

    @MainActor
    private final class TestMounterHost {
        let rootLayer: CALayer
        let mounter: DisplayItemMounter

        init() {
            rootLayer = CALayer()
            rootLayer.isGeometryFlipped = true
            mounter = DisplayItemMounter(container: rootLayer)
        }

        func imageLayers(in itemID: String) -> [DisplayImageLayer] {
            guard
                let itemLayer = (rootLayer.sublayers ?? [])
                    .compactMap({ $0 as? DisplayItemLayer })
                    .first(where: { $0.itemID == itemID })
            else { return [] }
            return (itemLayer.sublayers ?? []).compactMap { $0 as? DisplayImageLayer }
        }
    }

    private static func drainMainActorTasks() async {
        for _ in 0..<4 { await Task.yield() }
    }

    @Test func flippedLayerOrientationAndContentsRectRenderRightSideUp() throws {
        let img = try TestImageHelpers.makeQuadrantImage(width: 40, height: 40)
        let parent = CALayer()
        #if os(macOS)
            // AppKit's y axis points up, so the host flips its layer tree; UIKit's already points down.
            parent.isGeometryFlipped = true
        #endif
        parent.frame = CGRect(x: 0, y: 0, width: 40, height: 40)

        let itemLayer = DisplayItemLayer()
        itemLayer.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        parent.addSublayer(itemLayer)

        let imageHost = DisplayImageHost()
        let fullSlot = DisplayImageSlot(
            id: "photo", frame: CGRect(x: 0, y: 0, width: 40, height: 40),
            source: .image(img), contentMode: .fill)
        imageHost.show(
            itemID: "1", layer: itemLayer, slots: [fullSlot],
            appearance: .testAppearance, scale: 1, isVisible: true, isResizing: false)

        func renderAndSample(_ x: Int, _ yFromTop: Int) throws -> (UInt8, UInt8, UInt8) {
            var buf = [UInt8](repeating: 0, count: 40 * 40 * 4)
            let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let ctx = try #require(
                CGContext(
                    data: &buf, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 160,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.translateBy(x: 0, y: 40)
            ctx.scaleBy(x: 1, y: -1)
            parent.render(in: ctx)
            let i = (yFromTop * 40 + x) * 4
            return (buf[i], buf[i + 1], buf[i + 2])
        }

        let tl = try renderAndSample(5, 5)
        let tr = try renderAndSample(35, 5)
        let bl = try renderAndSample(5, 35)
        let br = try renderAndSample(35, 35)
        #expect(tl.0 > 200 && tl.1 < 50 && tl.2 < 50)  // Red
        #expect(tr.0 < 50 && tr.1 > 200 && tr.2 < 50)  // Green
        #expect(bl.0 < 50 && bl.1 < 50 && bl.2 > 200)  // Blue
        #expect(br.0 > 200 && br.1 > 200 && br.2 < 50)  // Yellow

        // Top-left crop (0, 0, 0.5, 0.5) must show Red across the layer.
        let cropSlot = DisplayImageSlot(
            id: "photo", frame: CGRect(x: 0, y: 0, width: 40, height: 40),
            source: .image(img), contentMode: .fill,
            contentsRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
        imageHost.show(
            itemID: "1", layer: itemLayer, slots: [cropSlot],
            appearance: .testAppearance, scale: 1, isVisible: true, isResizing: false)
        let cropped = try renderAndSample(20, 20)
        #expect(cropped.0 > 200 && cropped.1 < 50 && cropped.2 < 50)
    }

    @Test func syncCacheHitShowsImmediatelyWithZeroAsyncTasksAndZeroFade() async throws {
        let cachedImg = try TestImageHelpers.makeSolidImage(width: 200, height: 150)
        let provider = MockImageProvider()
        provider.state.withLock { $0.cached["hero"] = cachedImg }

        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 200, height: 400)))
        controller.attach(host)
        controller.setItems([ImageItem(id: "i1", key: "hero", aspectRatio: 4.0 / 3.0)])
        try await TestImageHelpers.waitUntil { host.isContentVisible }

        let mounterHost = TestMounterHost()
        mounterHost.mounter.setImageProvider(provider)
        mounterHost.mounter.place(
            controller, visible: CGRect(x: 0, y: 0, width: 200, height: 400),
            documentWidth: 200, appearance: .testAppearance, scale: 2, showsContent: true)

        let layers = mounterHost.imageLayers(in: "i1")
        try #require(layers.count == 1)
        #expect(layers[0].currentCGImage === cachedImg)
        #expect(layers[0].animationKeys() == nil)
        #expect(provider.state.withLock { $0.loadCount } == 0)
        // Opaque aspectFill image clears placeholder backgroundColor to avoid overdraw.
        #expect(layers[0].backgroundColor == nil)
    }

    @Test func asyncLoadCoalescesDeduplicatesHandlesFailureWithoutRetryStormAndReloadsOnProviderSwap()
        async throws
    {
        let finalImg = try TestImageHelpers.makeSolidImage(width: 200, height: 200, r: 0, g: 1, b: 0)
        let providerBImg = try TestImageHelpers.makeSolidImage(width: 200, height: 200, r: 0, g: 0, b: 1)
        let placeholderImg = try TestImageHelpers.makeSolidImage(width: 16, height: 16, r: 0.5, g: 0.5, b: 0.5)
        let provider = MockImageProvider()
        provider.state.withLock { $0.gateLoads = true }

        let items: [any DisplayItem] = [
            ImageItem(
                id: "a1", key: "shared-avatar", aspectRatio: 1, placeholder: placeholderImg,
                placeholderColor: .secondary),
            ImageItem(
                id: "a2", key: "shared-avatar", aspectRatio: 1, placeholder: placeholderImg,
                placeholderColor: .secondary),
            ImageItem(
                id: "fail",
                source: .key("broken"),
                sizing: .fixed(CGSize(width: 100, height: 100)),
                placeholderColor: .secondary,
                failureColor: .rgba(red: 1, green: 0, blue: 0, alpha: 1)),
        ]

        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 100, height: 600)))
        controller.attach(host)
        controller.setItems(items)
        try await TestImageHelpers.waitUntil { host.isContentVisible }
        controller.ensureVisibleItemsReady(in: CGRect(x: 0, y: 0, width: 100, height: 600))

        let mounterHost = TestMounterHost()
        mounterHost.mounter.setImageProvider(provider)
        mounterHost.mounter.place(
            controller, visible: CGRect(x: 0, y: 0, width: 100, height: 600),
            documentWidth: 100, appearance: .testAppearance, scale: 2, showsContent: true)

        try await TestImageHelpers.waitUntil {
            provider.state.withLock {
                $0.gatedContinuations["shared-avatar"]?.count == 1
                    && $0.gatedContinuations["broken"]?.count == 1
            }
        }
        #expect(provider.state.withLock { $0.requestedPriorities["shared-avatar"]?.count } == 1)
        #expect(provider.state.withLock { !$0.ranOnMainThread })
        #expect(mounterHost.imageLayers(in: "a1").first?.currentCGImage === placeholderImg)

        provider.resolve("shared-avatar", with: finalImg)
        provider.resolve("broken", with: nil)

        try await TestImageHelpers.waitUntil {
            mounterHost.imageLayers(in: "a1").first?.currentCGImage === finalImg
                && mounterHost.imageLayers(in: "a2").first?.currentCGImage === finalImg
                && mounterHost.imageLayers(in: "fail").first?.didFailLoad == true
        }
        let layer1 = try #require(mounterHost.imageLayers(in: "a1").first)
        let layer2 = try #require(mounterHost.imageLayers(in: "a2").first)
        #expect(layer1.contents as AnyObject === layer2.contents as AnyObject)

        // Subsequent placement passes must NOT retry-storm failed slots or clobber `didFailLoad`.
        let loadsBeforeRePlace = provider.state.withLock { $0.loadCount }
        mounterHost.mounter.place(
            controller, visible: CGRect(x: 0, y: 0, width: 100, height: 600),
            documentWidth: 100, appearance: .testAppearance, scale: 2, showsContent: true)
        #expect(provider.state.withLock { $0.loadCount } == loadsBeforeRePlace)
        #expect(mounterHost.imageLayers(in: "fail").first?.didFailLoad == true)

        // Mounting a 3rd item with the same key hits live weak dedup with zero additional loads.
        controller.replaceItems(
            3..<3,
            with: [ImageItem(id: "a3", key: "shared-avatar", aspectRatio: 1)])
        controller.ensureVisibleItemsReady(in: CGRect(x: 0, y: 0, width: 100, height: 600))
        mounterHost.mounter.place(
            controller, visible: CGRect(x: 0, y: 0, width: 100, height: 600),
            documentWidth: 100, appearance: .testAppearance, scale: 2, showsContent: true)
        #expect(mounterHost.imageLayers(in: "a3").first?.currentCGImage === finalImg)
        #expect(provider.state.withLock { $0.requestedPriorities["shared-avatar"]?.count } == 1)

        // Swapping providers clears weak cache and reloads mounted slots from the new provider.
        let providerB = MockImageProvider()
        providerB.state.withLock { $0.responses["shared-avatar"] = providerBImg }
        #expect(mounterHost.mounter.setImageProvider(providerB))
        mounterHost.mounter.place(
            controller, visible: CGRect(x: 0, y: 0, width: 100, height: 600),
            documentWidth: 100, appearance: .testAppearance, scale: 2, showsContent: true)
        try await TestImageHelpers.waitUntil {
            mounterHost.imageLayers(in: "a1").first?.currentCGImage === providerBImg
        }
    }

    @Test func priorityElevationKeptDemotionProgressGatingStaleProgressCancellationAndPrefetch()
        async throws
    {
        let progressImg = try TestImageHelpers.makeSolidImage(width: 40, height: 40, r: 0.2, g: 0.2, b: 0.8)
        let staleImg = try TestImageHelpers.makeSolidImage(width: 40, height: 40, r: 0.9, g: 0.1, b: 0.1)
        let provider = MockImageProvider()
        provider.state.withLock { $0.gateLoads = true }

        // 20 items x 200 pt each = 4,000 pt total. Viewport = 300 pt tall.
        // Visible: y 0..300 (items 0..1)
        // Drawn ahead (1.5 screens = 450 pt): y 0..750 (items 0..3; item 3 is nearby)
        // Preload ahead (3.0 screens = 900 pt): y 0..1200 (items 4..5 prefetched)
        let items: [any DisplayItem] = (0..<20).map { i in
            ImageItem(id: "img-\(i)", key: DisplayImageKey("k-\(i)"), aspectRatio: 1)
        }
        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 200, height: 300)))
        controller.attach(host)
        controller.setItems(items)
        try await TestImageHelpers.waitUntil { host.isContentVisible }
        controller.ensureVisibleItemsReady(in: CGRect(x: 0, y: 0, width: 200, height: 1400))

        let mounterHost = TestMounterHost()
        mounterHost.mounter.setImageProvider(provider)
        mounterHost.mounter.place(
            controller, visible: CGRect(x: 0, y: 0, width: 200, height: 300),
            documentWidth: 200, appearance: .testAppearance, scale: 2, showsContent: true)

        try await TestImageHelpers.waitUntil {
            provider.state.withLock { st in
                ["k-3", "k-4", "k-5"].allSatisfy { st.gatedContinuations[$0]?.isEmpty == false }
            }
        }
        #expect(provider.state.withLock { $0.requestedPriorities["k-0"] } == [.visible])
        #expect(provider.state.withLock { $0.requestedPriorities["k-3"]?.first } == .nearby)
        #expect(provider.state.withLock { $0.requestedPriorities["k-4"] } == [.prefetch])
        #expect(provider.state.withLock { $0.requestedPriorities["k-5"] } == [.prefetch])

        // Progressive scan for offscreen `.nearby` slot k-3 must be ignored until visible.
        provider.emitProgress(progressImg, for: "k-3")
        await Self.drainMainActorTasks()
        #expect(mounterHost.imageLayers(in: "img-3").first?.currentCGImage == nil)

        // Scroll item 3 into visible (y = 550):
        // - k-3 elevates to `.visible` and allows progressive frame
        // - k-0 moves into `kept` behind `drawn` (y=0..200 vs drawn.minY=400, kept.minY=100):
        //   must demote from `.visible` -> `.nearby` AND NOT be double-scheduled into prefetch!
        // - prefetched k-4 mounts as visible and joins its in-flight prefetch load.
        mounterHost.mounter.place(
            controller, visible: CGRect(x: 0, y: 550, width: 200, height: 300),
            documentWidth: 200, appearance: .testAppearance, scale: 2, showsContent: true)
        #expect(
            provider.state.withLock {
                $0.updatedPriorities.contains { $0.0 == "k-3" && $0.1 == .visible }
            })
        #expect(
            provider.state.withLock {
                $0.updatedPriorities.contains { $0.0 == "k-0" && $0.1 == .nearby }
            })
        #expect(provider.state.withLock { $0.requestedPriorities["k-0"] } == [.visible])
        #expect(
            provider.state.withLock {
                $0.updatedPriorities.contains { $0.0 == "k-4" && $0.1 == .visible }
            })
        #expect(provider.state.withLock { $0.requestedPriorities["k-4"] } == [.prefetch])
        #expect(provider.state.withLock { !$0.cancelledKeys.contains("k-4") })

        provider.emitProgress(progressImg, for: "k-3")
        try await TestImageHelpers.waitUntil {
            mounterHost.imageLayers(in: "img-3").first?.currentCGImage === progressImg
        }

        // Scroll far away so item 0 leaves `kept`: in-flight load for k-0 must cancel.
        host.viewportTop = 2500
        controller.ensureVisibleItemsReady(in: CGRect(x: 0, y: 2500, width: 200, height: 600))
        mounterHost.mounter.place(
            controller, visible: CGRect(x: 0, y: 2500, width: 200, height: 300),
            documentWidth: 200, appearance: .testAppearance, scale: 2, showsContent: true)
        try await TestImageHelpers.waitUntil {
            provider.state.withLock { st in ["k-0", "k-4"].allSatisfy(st.cancelledKeys.contains) }
        }

        // Re-mount item 0 (starting Load #2 for k-0), then emit stale progress from Load #1:
        // must be ignored because loadID no longer matches.
        host.viewportTop = 0
        mounterHost.mounter.place(
            controller, visible: CGRect(x: 0, y: 0, width: 200, height: 300),
            documentWidth: 200, appearance: .testAppearance, scale: 2, showsContent: true)
        try await TestImageHelpers.waitUntil {
            provider.state.withLock { ($0.progressCallbacks["k-0"]?.count ?? 0) >= 2 }
        }
        provider.emitProgress(staleImg, for: "k-0", callbackIndex: 0)
        await Self.drainMainActorTasks()
        #expect(mounterHost.imageLayers(in: "img-0").first?.currentCGImage == nil)

        mounterHost.mounter.releaseOffscreen(keeping: .null)
        mounterHost.mounter.imageHost.tearDown()
    }

    @Test func liveResizeKeepsCurrentImageThenUpgradesOnceSettledWithoutLoopingOnSmallImages() async throws {
        let smallImg = try TestImageHelpers.makeSolidImage(width: 200, height: 200, r: 0.1, g: 0.6, b: 0.9)
        let bigImg = try TestImageHelpers.makeSolidImage(width: 600, height: 600, r: 0.9, g: 0.2, b: 0.1)
        let provider = MockImageProvider()
        provider.state.withLock { $0.responses["photo"] = smallImg }

        let imageHost = DisplayImageHost()
        _ = imageHost.setProvider(provider)
        let itemLayer = DisplayItemLayer()

        let smallSlot = DisplayImageSlot(
            id: "s", frame: CGRect(x: 0, y: 0, width: 100, height: 100), source: .key("photo"))
        imageHost.show(
            itemID: "1", layer: itemLayer, slots: [smallSlot],
            appearance: .testAppearance, scale: 2, isVisible: true, isResizing: false)
        let layer = try #require((itemLayer.sublayers ?? []).compactMap { $0 as? DisplayImageLayer }.first)
        try await TestImageHelpers.waitUntil { layer.currentCGImage === smallImg }
        #expect(provider.state.withLock { $0.loadCount } == 1)

        // Growing during live resize keeps `smallImg` without firing a new load.
        let largeSlot = DisplayImageSlot(
            id: "s", frame: CGRect(x: 0, y: 0, width: 300, height: 300), source: .key("photo"))
        imageHost.show(
            itemID: "1", layer: itemLayer, slots: [largeSlot],
            appearance: .testAppearance, scale: 2, isVisible: true, isResizing: true)
        #expect(layer.currentCGImage === smallImg)
        #expect(provider.state.withLock { $0.loadCount } == 1)

        // Once resize settles, requests the higher-res bitmap while keeping `smallImg` onscreen.
        provider.state.withLock { $0.responses["photo"] = bigImg }
        imageHost.show(
            itemID: "1", layer: itemLayer, slots: [largeSlot],
            appearance: .testAppearance, scale: 2, isVisible: true, isResizing: false)
        try await TestImageHelpers.waitUntil { layer.currentCGImage === bigImg }
        #expect(provider.state.withLock { $0.loadCount } == 2)

        // Re-placing at the same size (even if the returned image was smaller than the slot) must not re-fetch.
        provider.state.withLock { $0.responses["tiny"] = smallImg }
        let tinyInBigSlot = DisplayImageSlot(
            id: "s", frame: CGRect(x: 0, y: 0, width: 400, height: 400), source: .key("tiny"))
        imageHost.show(
            itemID: "1", layer: itemLayer, slots: [tinyInBigSlot],
            appearance: .testAppearance, scale: 2, isVisible: true, isResizing: false)
        try await TestImageHelpers.waitUntil { layer.currentCGImage === smallImg }
        let countAfterLoad = provider.state.withLock { $0.loadCount }
        imageHost.show(
            itemID: "1", layer: itemLayer, slots: [tinyInBigSlot],
            appearance: .testAppearance, scale: 2, isVisible: true, isResizing: false)
        #expect(provider.state.withLock { $0.loadCount } == countAfterLoad)

        // Resizing while a load is in flight keeps it instead of restarting it every frame.
        provider.state.withLock { $0.gateLoads = true }
        for width in [100, 140, 180] as [CGFloat] {
            let slot = DisplayImageSlot(
                id: "s", frame: CGRect(x: 0, y: 0, width: width, height: width), source: .key("pending"))
            imageHost.show(
                itemID: "1", layer: itemLayer, slots: [slot],
                appearance: .testAppearance, scale: 2, isVisible: true, isResizing: width > 100)
        }
        try await TestImageHelpers.waitUntil { provider.state.withLock { $0.loadCount } == countAfterLoad + 1 }
        await Self.drainMainActorTasks()
        #expect(provider.state.withLock { $0.cancelledKeys.isEmpty })
        provider.resolve("pending", with: bigImg)
        try await TestImageHelpers.waitUntil { layer.currentCGImage === bigImg }
    }

    @Test func duplicateSlotIDsNeverLeakAndSlotReplacementPreservesExactZOrder() throws {
        let imgA = try TestImageHelpers.makeSolidImage(width: 20, height: 20, r: 1, g: 0, b: 0)
        let imgB = try TestImageHelpers.makeSolidImage(width: 20, height: 20, r: 0, g: 1, b: 0)
        let imgC = try TestImageHelpers.makeSolidImage(width: 20, height: 20, r: 0, g: 0, b: 1)

        let itemLayer = DisplayItemLayer()
        let host = DisplayImageHost()

        // Duplicate slot IDs across repeated passes must keep exact sublayer count (no leaks).
        let dupSlots = [
            DisplayImageSlot(id: "dup", frame: CGRect(x: 0, y: 0, width: 20, height: 20), source: .image(imgA)),
            DisplayImageSlot(id: "dup", frame: CGRect(x: 24, y: 0, width: 20, height: 20), source: .image(imgB)),
        ]
        for _ in 0..<3 {
            host.show(
                itemID: "item", layer: itemLayer, slots: dupSlots,
                appearance: .testAppearance, scale: 1, isVisible: true, isResizing: false)
        }
        let dupLayers = (itemLayer.sublayers ?? []).compactMap { $0 as? DisplayImageLayer }
        #expect(dupLayers.count == 2)
        #expect(dupLayers[0].currentCGImage === imgA)
        #expect(dupLayers[1].currentCGImage === imgB)

        // Replacing ["a", "b"] with ["b", "c"] must preserve sublayer z-order ["b", "c"].
        let ab = [
            DisplayImageSlot(id: "a", frame: CGRect(x: 0, y: 0, width: 20, height: 20), source: .image(imgA)),
            DisplayImageSlot(id: "b", frame: CGRect(x: 24, y: 0, width: 20, height: 20), source: .image(imgB)),
        ]
        host.show(
            itemID: "item", layer: itemLayer, slots: ab,
            appearance: .testAppearance, scale: 1, isVisible: true, isResizing: false)
        let bc = [
            DisplayImageSlot(id: "b", frame: CGRect(x: 0, y: 0, width: 20, height: 20), source: .image(imgB)),
            DisplayImageSlot(id: "c", frame: CGRect(x: 24, y: 0, width: 20, height: 20), source: .image(imgC)),
        ]
        host.show(
            itemID: "item", layer: itemLayer, slots: bc,
            appearance: .testAppearance, scale: 1, isVisible: true, isResizing: false)
        let bcLayers = (itemLayer.sublayers ?? []).compactMap { $0 as? DisplayImageLayer }
        #expect(bcLayers.count == 2)
        #expect(bcLayers[0].currentCGImage === imgB)
        #expect(bcLayers[1].currentCGImage === imgC)

        host.remove(itemID: "item", layer: itemLayer)
        #expect((itemLayer.sublayers ?? []).compactMap { $0 as? DisplayImageLayer }.isEmpty)
    }

    @Test func layerZOrderPlacesBackgroundBelowImagesBelowSelectionBelowBands() throws {
        let img = try TestImageHelpers.makeSolidImage(width: 40, height: 40)
        struct CardItem: SelectablePreparedItem, ImagePreparedItem {
            let size = CGSize(width: 120, height: 80)
            let layout: TextLayout
            let img: CGImage
            var backgroundShape: DisplayBackgroundShape? {
                DisplayBackgroundShape(frame: CGRect(origin: .zero, size: size), fill: .secondary)
            }
            var textSegments: [TextSegment] {
                [TextSegment(layout: layout, origin: .zero, start: 0)]
            }
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
                TextRenderer.draw(layout, at: .zero, clip: clip, colors: displayContext.colors, in: context)
            }
            func imageSlots() -> [DisplayImageSlot] {
                [DisplayImageSlot(id: "bg", frame: CGRect(x: 0, y: 0, width: 40, height: 40), source: .image(img))]
            }
        }

        let textLayout = TextLayoutEngine.layout(
            StyledText("Badge", font: .system(size: 13), style: TextRunStyle(color: .primary)),
            width: 120)
        let card = CardItem(layout: textLayout, img: img)
        let key = LayoutKey(contentVersion: 1, width: 120, themeVersion: 0)
        let itemLayer = DisplayItemLayer()
        itemLayer.frame = CGRect(origin: .zero, size: card.size)
        itemLayer.show(
            itemID: "c1", entry: PreparedEntry(itemID: "c1", key: key, content: card),
            appearance: .testAppearance, scale: 1)
        itemLayer.showSelection(0..<5, color: CGColor(gray: 0.5, alpha: 0.3))
        itemLayer.drawBands(
            in: CGRect(origin: .zero, size: card.size), visible: CGRect(origin: .zero, size: card.size))

        let host = DisplayImageHost()
        host.show(
            itemID: "c1", layer: itemLayer, slots: card.imageSlots(),
            appearance: .testAppearance, scale: 1, isVisible: true, isResizing: false)

        let sublayers = try #require(itemLayer.sublayers)
        let imgIndex = try #require(sublayers.firstIndex { $0 is DisplayImageLayer })
        let selIndex = try #require(sublayers.firstIndex { $0 is CAShapeLayer })
        let bandIndex = try #require(sublayers.firstIndex { $0 is DisplayBandLayer })
        #expect(imgIndex == 1)  // index 0 is backgroundShape
        #expect(imgIndex < selIndex)
        #expect(selIndex < bandIndex)
    }

    @Test func offscreenLoadsAreConcurrencyCappedCancelledCleanlyAndPromotedImmediatelyWhenVisible()
        async throws
    {
        let img = try TestImageHelpers.makeSolidImage(width: 40, height: 40, r: 0.2, g: 0.7, b: 0.4)
        let provider = MockImageProvider()
        provider.state.withLock { $0.gateLoads = true }

        let host = DisplayImageHost()
        _ = host.setProvider(provider)

        let cap = DisplayImageHost.maxConcurrentOffscreenLoads
        let totalNearby = cap + 3
        let itemLayers = (0..<totalNearby).map { _ in DisplayItemLayer() }
        let slotFrame = CGRect(x: 0, y: 0, width: 40, height: 40)

        for index in 0..<totalNearby {
            let slot = DisplayImageSlot(
                id: "s", frame: slotFrame, source: .key(DisplayImageKey("n-\(index)")))
            host.show(
                itemID: "item-\(index)", layer: itemLayers[index], slots: [slot],
                appearance: .testAppearance, scale: 1, isVisible: false, isResizing: false)
        }

        let droppedKey = DisplayImageKey("n-\(cap)")
        let promotedKey = DisplayImageKey("n-\(cap + 1)")
        let pumpedKey = DisplayImageKey("n-\(cap + 2)")

        try await TestImageHelpers.waitUntil {
            provider.state.withLock { $0.loadCount == cap }
        }
        await Self.drainMainActorTasks()
        #expect(provider.state.withLock { $0.loadCount } == cap)
        #expect(provider.state.withLock { $0.requestedPriorities[droppedKey] } == nil)

        // Cancelling a queued nearby load (index `cap`) drops it without ever invoking `loadImage`.
        host.remove(itemID: "item-\(cap)", layer: itemLayers[cap])

        // Promoting another queued nearby load (index `cap + 1`) to visible dispatches it immediately.
        let promotedSlot = DisplayImageSlot(
            id: "s", frame: slotFrame, source: .key(promotedKey))
        host.show(
            itemID: "item-\(cap + 1)", layer: itemLayers[cap + 1], slots: [promotedSlot],
            appearance: .testAppearance, scale: 1, isVisible: true, isResizing: false)
        try await TestImageHelpers.waitUntil {
            provider.state.withLock {
                $0.requestedPriorities[promotedKey]?.first == .visible
            }
        }
        #expect(provider.state.withLock { $0.requestedPriorities[droppedKey] } == nil)

        // Completing one active nearby load pumps the remaining queued nearby load (`cap + 2`).
        provider.resolve("n-0", with: img)
        try await TestImageHelpers.waitUntil {
            provider.state.withLock { $0.requestedPriorities[pumpedKey]?.first == .nearby }
        }
        #expect(provider.state.withLock { $0.requestedPriorities[droppedKey] } == nil)

        // Prefetches queue behind the cap in the given (nearest-first) order, completed ones are
        // reused on mount without a provider cache, and they are cancelled once they leave the
        // preload window.
        let prefetches = ["p-near", "p-far", "p-queued"].map { name in
            let key = DisplayImageKey(name)
            return DisplayImageRequest(
                key: key, slot: DisplayImageSlot(id: "s", frame: slotFrame, source: .key(key)), scale: 1)
        }
        host.updatePrefetch(prefetches)
        await Self.drainMainActorTasks()
        #expect(provider.state.withLock { $0.requestedPriorities["p-near"] } == nil)
        provider.resolve("n-1", with: img)
        try await TestImageHelpers.waitUntil {
            provider.state.withLock { $0.requestedPriorities["p-near"] == [.prefetch] }
        }
        #expect(provider.state.withLock { $0.requestedPriorities["p-far"] } == nil)
        provider.resolve("p-near", with: img)
        try await TestImageHelpers.waitUntil {
            provider.state.withLock { $0.requestedPriorities["p-far"] == [.prefetch] }
        }
        let mountedLayer = DisplayItemLayer()
        host.show(
            itemID: "p-item", layer: mountedLayer,
            slots: [DisplayImageSlot(id: "s", frame: slotFrame, source: .key("p-near"))],
            appearance: .testAppearance, scale: 1, isVisible: true, isResizing: false)
        let mountedImage = (mountedLayer.sublayers ?? []).compactMap { $0 as? DisplayImageLayer }.first
        #expect(mountedImage?.currentCGImage === img)
        host.updatePrefetch([])
        try await TestImageHelpers.waitUntil {
            provider.state.withLock { $0.cancelledKeys.contains("p-far") }
        }
        await Self.drainMainActorTasks()
        #expect(provider.state.withLock { $0.requestedPriorities["p-near"] } == [.prefetch])
        #expect(provider.state.withLock { $0.requestedPriorities["p-queued"] } == nil)

        host.tearDown()
    }
}
