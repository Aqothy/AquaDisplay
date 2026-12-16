import CoreGraphics
import Foundation

@MainActor
final class DisplayImageHost {
    private struct SlotToken: Hashable {
        let itemID: String
        let slotID: String
    }

    private struct WeakKey: Hashable {
        let key: DisplayImageKey
        let dynamicRange: DisplayImageDynamicRange
    }

    private struct WeakBox {
        weak var shared: SharedCGImage?
    }

    private struct Waiter {
        let token: SlotToken
        let generation: Int
        weak var layer: DisplayImageLayer?
        var slot: DisplayImageSlot
        var appearance: DisplayAppearance
        var scale: CGFloat
        var isVisible: Bool

        var priority: DisplayImagePriority { isVisible ? .visible : .nearby }
    }

    // Caps concurrent offscreen (`.nearby` and `.prefetch`) loads so high-velocity flings across
    // hundreds of uncached images never spawn unbounded concurrent decoders or spike transient
    // memory. Queued `.nearby` loads start before queued prefetches. `.visible` loads always
    // dispatch immediately and bypass this limit.
    static let maxConcurrentOffscreenLoads = 4

    private final class InFlightLoad {
        let id: UInt64
        let request: DisplayImageRequest
        var priority: DisplayImagePriority
        var waiters: [Waiter]
        var task: Task<Void, Never>?
        var countsTowardOffscreenLimit = false
        // Kept alive without waiters while its request is in the preload window.
        var isPrefetch = false

        var desiredPriority: DisplayImagePriority? {
            waiters.map(\.priority).max() ?? (isPrefetch ? .prefetch : nil)
        }

        init(id: UInt64, request: DisplayImageRequest, priority: DisplayImagePriority, waiters: [Waiter]) {
            self.id = id
            self.request = request
            self.priority = priority
            self.waiters = waiters
        }
    }

    private(set) var provider: (any DisplayImageProvider)?
    private var nextLoadID: UInt64 = 0
    private var inFlight: [DisplayImageRequest: InFlightLoad] = [:]
    private var slotRequests: [SlotToken: DisplayImageRequest] = [:]
    private var pendingNearbyQueue: [DisplayImageRequest] = []
    private var pendingPrefetchQueue: [DisplayImageRequest] = []
    private var activeOffscreenLoads = 0
    private var weakImages: [WeakKey: WeakBox] = [:]
    private var prefetchRequests: Set<DisplayImageRequest> = []
    // Completed prefetches stay alive while in the preload window so mounting reuses them even
    // when the provider has no memory cache.
    private var prefetchedImages: [DisplayImageRequest: SharedCGImage] = [:]

    // Returns true when the provider actually changed so the caller resets mounted layers and re-places.
    func setProvider(_ newProvider: (any DisplayImageProvider)?) -> Bool {
        guard provider !== newProvider else { return false }
        cancelAllLoads()
        weakImages.removeAll()
        provider = newProvider
        return true
    }

    func show(
        itemID: String,
        layer itemLayer: DisplayItemLayer,
        slots: [DisplayImageSlot],
        appearance: DisplayAppearance,
        scale: CGFloat,
        isVisible: Bool,
        isResizing: Bool
    ) {
        let (entries, removedTokens) = itemLayer.syncImageLayers(for: slots)
        for removed in removedTokens {
            cancelLoad(for: SlotToken(itemID: itemID, slotID: removed))
        }
        for (slot, entry) in zip(slots, entries) {
            let token = SlotToken(itemID: itemID, slotID: entry.token)
            configure(
                entry.layer, token: token, slot: slot, appearance: appearance, scale: scale,
                isVisible: isVisible, isResizing: isResizing)
        }
    }

    func demoteToOffscreen(itemID: String, layer itemLayer: DisplayItemLayer) {
        for slotToken in itemLayer.imageLayerTokens {
            let token = SlotToken(itemID: itemID, slotID: slotToken)
            guard let request = slotRequests[token],
                let load = inFlight[request],
                let index = load.waiters.firstIndex(where: { $0.token == token }),
                load.waiters[index].isVisible
            else { continue }
            load.waiters[index].isVisible = false
            syncPriority(of: load)
        }
    }

    func remove(itemID: String, layer itemLayer: DisplayItemLayer) {
        for removed in itemLayer.releaseImageLayers() {
            cancelLoad(for: SlotToken(itemID: itemID, slotID: removed))
        }
    }

    // Prefetches are `.prefetch`-priority loads, so a slot that mounts while its prefetch is in
    // flight joins that load. `desired` is ordered nearest-first.
    func updatePrefetch(_ desired: [DisplayImageRequest]) {
        guard let provider else { return }
        var next: Set<DisplayImageRequest> = []
        var queue: [DisplayImageRequest] = []
        for request in desired where next.insert(request).inserted {
            if let load = inFlight[request] {
                if !load.isPrefetch {
                    load.isPrefetch = true
                    syncPriority(of: load)
                }
                if load.task == nil && load.waiters.isEmpty { queue.append(request) }
            } else if !prefetchRequests.contains(request), liveWeakImage(for: request) == nil,
                provider.cachedImage(for: request) == nil
            {
                nextLoadID &+= 1
                let load = InFlightLoad(id: nextLoadID, request: request, priority: .prefetch, waiters: [])
                load.isPrefetch = true
                inFlight[request] = load
                queue.append(request)
            }
        }
        pendingPrefetchQueue = queue
        let stale = prefetchRequests.subtracting(next)
        for request in stale { endPrefetch(request) }
        releaseOffMain(stale.compactMap { prefetchedImages.removeValue(forKey: $0) })
        prefetchRequests = next
        pumpOffscreenQueue()
    }

    func releaseOffscreen() {
        for request in prefetchRequests { endPrefetch(request) }
        prefetchRequests.removeAll()
        releasePrefetchedImages()
        let offscreenTokens = slotRequests.keys.filter { token in
            guard let request = slotRequests[token], let load = inFlight[request],
                let waiter = load.waiters.first(where: { $0.token == token })
            else { return true }
            return !waiter.isVisible
        }
        for token in offscreenTokens { cancelLoad(for: token) }
        if inFlight.isEmpty {
            pendingNearbyQueue.removeAll()
            pendingPrefetchQueue.removeAll()
        }
        pruneWeakCache()
        DisplayImageLayer.discardRetiredImages()
    }

    func tearDown() {
        cancelAllLoads()
        weakImages.removeAll()
        DisplayImageLayer.discardRetiredImages()
    }

    private func configure(
        _ layer: DisplayImageLayer,
        token: SlotToken,
        slot: DisplayImageSlot,
        appearance: DisplayAppearance,
        scale: CGFloat,
        isVisible: Bool,
        isResizing: Bool
    ) {
        switch slot.source {
        case .image(let cgImage):
            cancelLoad(for: token)
            if layer.isShowingDirectImage, layer.currentCGImage === cgImage {
                layer.applyStyle(slot, appearance: appearance, scale: scale)
            } else {
                layer.showDirectImage(
                    SharedCGImage(cgImage), slot: slot, appearance: appearance, scale: scale)
            }

        case .key(let key, let placeholder):
            let request = DisplayImageRequest(key: key, slot: slot, scale: scale)

            if layer.matchesLoaded(
                key: key, dynamicRange: slot.dynamicRange, targetPixelSize: request.targetPixelSize,
                contentMode: slot.contentMode, isResizing: isResizing)
            {
                cancelLoad(for: token)
                layer.applyStyle(slot, appearance: appearance, scale: scale)
                return
            }

            if let shared = liveWeakImage(for: request)
                ?? provider?.cachedImage(for: request).map({
                    let box = SharedCGImage($0)
                    storeWeakBox(box, key: key, dynamicRange: slot.dynamicRange)
                    return box
                })
            {
                cancelLoad(for: token)
                layer.bumpGeneration()
                layer.showLoadedImage(
                    shared, key: key, dynamicRange: slot.dynamicRange,
                    requestedPixelSize: request.targetPixelSize, slot: slot,
                    appearance: appearance, scale: scale, animateFade: false)
                return
            }

            // Preserve terminal failure until source, provider, or mount changes so placement doesn't retry-storm.
            if layer.matchesFailed(key: key, dynamicRange: slot.dynamicRange) {
                cancelLoad(for: token)
                layer.applyStyle(slot, appearance: appearance, scale: scale)
                return
            }

            // Live resize keeps an in-flight load for the same image instead of restarting it every frame.
            if let currentRequest = slotRequests[token],
                currentRequest == request
                    || (isResizing && currentRequest.key == key
                        && currentRequest.dynamicRange == slot.dynamicRange),
                let load = inFlight[currentRequest],
                let index = load.waiters.firstIndex(where: { $0.token == token })
            {
                load.waiters[index].slot = slot
                load.waiters[index].appearance = appearance
                load.waiters[index].scale = scale
                load.waiters[index].isVisible = isVisible
                layer.applyStyle(slot, appearance: appearance, scale: scale)
                syncPriority(of: load)
                return
            }

            // Keep the lower-resolution image onscreen while upgrading the same key.
            cancelLoad(for: token)
            layer.bumpGeneration()
            if layer.isLoaded(key: key, dynamicRange: slot.dynamicRange) {
                layer.applyStyle(slot, appearance: appearance, scale: scale)
            } else {
                layer.showPlaceholder(
                    placeholder.map(SharedCGImage.init), slot: slot, appearance: appearance,
                    scale: scale)
            }

            guard let provider else { return }
            let waiter = Waiter(
                token: token, generation: layer.generation, layer: layer, slot: slot,
                appearance: appearance, scale: scale, isVisible: isVisible)
            enqueue(waiter, for: request, provider: provider)
        }
    }

    private func enqueue(
        _ waiter: Waiter, for request: DisplayImageRequest, provider: any DisplayImageProvider
    ) {
        slotRequests[waiter.token] = request
        if let existing = inFlight[request] {
            existing.waiters.append(waiter)
            syncPriority(of: existing)
            return
        }
        nextLoadID &+= 1
        let loadID = nextLoadID
        let initialPriority = waiter.priority
        let load = InFlightLoad(id: loadID, request: request, priority: initialPriority, waiters: [waiter])
        inFlight[request] = load
        if initialPriority == .visible || activeOffscreenLoads < Self.maxConcurrentOffscreenLoads {
            startLoad(load, provider: provider)
        } else {
            pendingNearbyQueue.append(request)
        }
    }

    private func startLoad(_ load: InFlightLoad, provider: any DisplayImageProvider) {
        guard load.task == nil else { return }
        let loadID = load.id
        let request = load.request
        let initialPriority = load.priority
        if initialPriority != .visible {
            load.countsTowardOffscreenLimit = true
            activeOffscreenLoads += 1
        }
        // Detach so `provider.loadImage` never inherits `@MainActor` isolation (critical under
        // Swift 6.2 `NonisolatedNonsendingByDefault`, where nonisolated async methods stay on
        // the caller's actor unless detached).
        load.task = Task.detached(priority: initialPriority.taskPriority) { [weak self, provider] in
            let image = await provider.loadImage(
                for: request,
                priority: initialPriority,
                onProgress: { [weak self] partial in
                    let shared = SharedCGImage(partial)
                    Task { @MainActor [weak self] in
                        self?.deliverProgress(shared, loadID: loadID, for: request)
                    }
                })
            // Cancelled results are dropped here so their pixels are freed off the main thread.
            let shared = Task.isCancelled ? nil : image.map(SharedCGImage.init)
            await MainActor.run { [weak self] in
                self?.finishLoad(loadID: loadID, request: request, result: shared)
            }
        }
    }

    private func pumpOffscreenQueue() {
        guard let provider else { return }
        while activeOffscreenLoads < Self.maxConcurrentOffscreenLoads {
            let request: DisplayImageRequest
            if !pendingNearbyQueue.isEmpty {
                request = pendingNearbyQueue.removeFirst()
            } else if !pendingPrefetchQueue.isEmpty {
                request = pendingPrefetchQueue.removeFirst()
            } else {
                break
            }
            guard let load = inFlight[request], load.task == nil else { continue }
            startLoad(load, provider: provider)
        }
    }

    private func deliverProgress(
        _ shared: SharedCGImage, loadID: UInt64, for request: DisplayImageRequest
    ) {
        guard let load = inFlight[request], load.id == loadID else { return }
        for waiter in load.waiters where waiter.isVisible {
            guard let layer = waiter.layer, layer.generation == waiter.generation else { continue }
            layer.showProgressImage(
                shared, slot: waiter.slot, appearance: waiter.appearance, scale: waiter.scale)
        }
    }

    private func finishLoad(
        loadID: UInt64, request: DisplayImageRequest, result: SharedCGImage?
    ) {
        guard let load = inFlight[request], load.id == loadID else { return }
        inFlight.removeValue(forKey: request)
        releaseOffscreenSlot(of: load)
        for waiter in load.waiters where slotRequests[waiter.token] == request {
            slotRequests.removeValue(forKey: waiter.token)
        }
        pumpOffscreenQueue()
        if let result {
            storeWeakBox(result, key: request.key, dynamicRange: request.dynamicRange)
            if load.isPrefetch { prefetchedImages[request] = result }
            for waiter in load.waiters {
                guard let layer = waiter.layer, layer.generation == waiter.generation else {
                    continue
                }
                let animateFade = waiter.isVisible && !layer.isShowingLoadedImage
                layer.showLoadedImage(
                    result, key: request.key, dynamicRange: request.dynamicRange,
                    requestedPixelSize: request.targetPixelSize, slot: waiter.slot,
                    appearance: waiter.appearance, scale: waiter.scale, animateFade: animateFade)
            }
        } else {
            for waiter in load.waiters {
                guard let layer = waiter.layer, layer.generation == waiter.generation else {
                    continue
                }
                if layer.isShowingLoadedImage {
                    layer.recordUpgradeFailure(requestedPixelSize: request.targetPixelSize)
                } else {
                    layer.showFailure(
                        key: request.key, dynamicRange: request.dynamicRange,
                        slot: waiter.slot, appearance: waiter.appearance, scale: waiter.scale)
                }
            }
        }
    }

    private func cancelLoad(for token: SlotToken) {
        guard let request = slotRequests.removeValue(forKey: token),
            let load = inFlight[request]
        else { return }
        load.waiters.removeAll { $0.token == token }
        if load.waiters.isEmpty && !load.isPrefetch {
            drop(load)
        } else {
            syncPriority(of: load)
        }
    }

    private func endPrefetch(_ request: DisplayImageRequest) {
        guard let load = inFlight[request], load.isPrefetch else { return }
        load.isPrefetch = false
        if load.waiters.isEmpty { drop(load) }
    }

    private func drop(_ load: InFlightLoad) {
        inFlight.removeValue(forKey: load.request)
        releaseOffscreenSlot(of: load)
        load.task?.cancel()
        pumpOffscreenQueue()
    }

    private func releaseOffscreenSlot(of load: InFlightLoad) {
        guard load.countsTowardOffscreenLimit else { return }
        load.countsTowardOffscreenLimit = false
        activeOffscreenLoads -= 1
    }

    private func syncPriority(of load: InFlightLoad) {
        guard let nextPriority = load.desiredPriority, nextPriority != load.priority else { return }
        load.priority = nextPriority
        if load.task == nil {
            if nextPriority == .visible, let provider {
                startLoad(load, provider: provider)
            } else if nextPriority == .nearby {
                pendingNearbyQueue.append(load.request)
                pumpOffscreenQueue()
            }
            return
        }
        provider?.updatePriority(nextPriority, for: load.request)
        if load.countsTowardOffscreenLimit && nextPriority == .visible {
            releaseOffscreenSlot(of: load)
            pumpOffscreenQueue()
        } else if !load.countsTowardOffscreenLimit && nextPriority != .visible {
            load.countsTowardOffscreenLimit = true
            activeOffscreenLoads += 1
        }
    }

    private func cancelAllLoads() {
        for load in inFlight.values { load.task?.cancel() }
        inFlight.removeAll()
        slotRequests.removeAll()
        pendingNearbyQueue.removeAll()
        pendingPrefetchQueue.removeAll()
        prefetchRequests.removeAll()
        releasePrefetchedImages()
        activeOffscreenLoads = 0
    }

    private func releasePrefetchedImages() {
        releaseOffMain(prefetchedImages.values)
        prefetchedImages.removeAll()
    }

    private func liveWeakImage(for request: DisplayImageRequest) -> SharedCGImage? {
        let weakKey = WeakKey(key: request.key, dynamicRange: request.dynamicRange)
        guard let shared = weakImages[weakKey]?.shared else {
            weakImages.removeValue(forKey: weakKey)
            return nil
        }
        guard
            DisplayImageCache.satisfies(
                pixelWidth: shared.width, pixelHeight: shared.height,
                targetPixelSize: request.targetPixelSize, contentMode: request.contentMode)
        else { return nil }
        return shared
    }

    private func storeWeakBox(
        _ shared: SharedCGImage, key: DisplayImageKey, dynamicRange: DisplayImageDynamicRange
    ) {
        let weakKey = WeakKey(key: key, dynamicRange: dynamicRange)
        if let existing = weakImages[weakKey]?.shared {
            let existingPixels = existing.width * existing.height
            let newPixels = shared.width * shared.height
            if existingPixels > newPixels { return }
        }
        weakImages[weakKey] = WeakBox(shared: shared)
    }

    private func pruneWeakCache() {
        weakImages = weakImages.filter { $0.value.shared != nil }
    }
}
