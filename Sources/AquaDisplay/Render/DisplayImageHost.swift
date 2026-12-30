import CoreGraphics
import Foundation

/// One request to the provider, for all the slots that wait for it.
@MainActor
final class DisplayImageLoad {
    let request: DisplayImageRequest
    var layers: [DisplayImageLayer] = []
    /// How far its item is from the view, while that is in the preload window.
    var prefetchDistance: CGFloat?
    /// The priority the provider was last told.
    var priority = DisplayImagePriority.prefetch
    var task: Task<Void, Never>?

    init(_ request: DisplayImageRequest) {
        self.request = request
    }

    /// How much the image is wanted now, or `nil` if it isn't.
    var demand: (priority: DisplayImagePriority, distance: CGFloat)? {
        if let nearest = layers.lazy.map(\.distance).min() { return (nearest < 0 ? .visible : .nearby, nearest) }
        return prefetchDistance.map { (.prefetch, $0) }
    }
}

/// Runs the app's image loads. Decoding keeps a thread busy, and text is laid out and drawn on the few threads that
/// Swift's tasks share, so it would wait for images decoded there.
private final class DisplayImageExecutor: TaskExecutor {
    static let shared = DisplayImageExecutor()
    private let queue = OperationQueue()

    private init() {
        queue.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount - 1)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let isInView = job.priority.rawValue >= TaskPriority.userInitiated.rawValue
        let job = UnownedJob(job)
        let operation = BlockOperation { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
        operation.qualityOfService = isInView ? .userInitiated : .utility
        operation.queuePriority = isInView ? .high : .normal
        queue.addOperation(operation)
    }
}

/// Finds the images for the slots near the view: shown ones, those in the provider's cache, or loaded ones.
@MainActor
final class DisplayImageHost {
    struct WeakImage {
        weak var image: SharedCGImage?
    }

    // Caps concurrent offscreen (`.nearby` and `.prefetch`) loads so high-velocity flings across
    // hundreds of uncached images never spawn unbounded concurrent decoders or spike transient
    // memory. `.visible` loads bypass this limit.
    static let maxConcurrentOffscreenLoads = 4

    private(set) var provider: (any DisplayImageProvider)?
    /// Is told of the images that came.
    weak var controller: DisplayController?
    /// Those it wasn't told of yet.
    private var arrivals: [DisplayImageKey: CGSize] = [:]
    private(set) var loads: [DisplayImageRequest: DisplayImageLoad] = [:]
    private var preloadWindow: [DisplayImageRequest: CGFloat] = [:]
    /// The images that arrived for the preload window, as a provider may not cache them.
    private var prefetched: [DisplayImageRequest: SharedCGImage] = [:]
    /// The images in use, for other slots that want the same.
    private(set) var liveImages: [DisplayImageAsset: WeakImage] = [:]
    private var liveImagesPruneAt = 256

    // Returns true when the provider actually changed so the caller resets mounted layers and re-places.
    func setProvider(_ newProvider: (any DisplayImageProvider)?) -> Bool {
        guard provider !== newProvider else { return false }
        tearDown()
        provider = newProvider
        return true
    }

    /// Shows `slots` in `itemLayer`. Call ``updateLoads()`` once all items are shown.
    func show(
        _ slots: [DisplayImageSlot], in itemLayer: DisplayItemLayer, appearance: DisplayAppearance, scale: CGFloat,
        visible: CGRect, isResizing: Bool
    ) {
        itemLayer.syncImageLayers(for: slots)
        for (slot, layer) in zip(slots, itemLayer.imageLayers) {
            let distance = slot.frame.verticalDistance(to: visible)
            // What failed out of view is tried again when it comes into view, as the network may be back.
            if layer.distance >= 0, distance < 0 { layer.forgetFailure() }
            layer.distance = distance
            layer.applyStyle(slot, appearance: appearance, scale: scale)
            var load: DisplayImageLoad?
            switch slot.source {
            case .image(let image):
                if layer.state != .direct || layer.image?.cgImage !== image {
                    layer.show(SharedCGImage(image), as: .direct)
                }
            case .key(let key, let placeholder):
                load = showImage(
                    for: DisplayImageRequest(key: key, slot: slot, scale: scale), placeholder: placeholder, in: layer,
                    isResizing: isResizing)
            }
            if layer.load !== load { layer.load = load }
        }
    }

    /// Shows the best image there is now, and returns the load for a better one if `layer` has to wait for it.
    private func showImage(
        for request: DisplayImageRequest, placeholder: CGImage?, in layer: DisplayImageLayer, isResizing: Bool
    ) -> DisplayImageLoad? {
        let isLoaded = layer.state == .loaded(request.asset)
        if isLoaded, isResizing || layer.image?.covers(request) == true { return nil }
        if let image = availableImage(for: request) {
            layer.show(image, as: .loaded(request.asset))
            return nil
        }
        // Placing alone doesn't try again, only once the layer forgets that it failed.
        if layer.state == .failed(request.asset) { return nil }
        // A live resize keeps the load it has instead of starting another each frame.
        if let load = layer.load, load.request == request || isResizing && load.request.asset == request.asset {
            return load
        }
        // The image shown now stays until the sharper one is there.
        if !isLoaded || provider == nil { layer.show(placeholder.map { SharedCGImage($0) }, as: .placeholder) }
        return provider == nil ? nil : listedLoad(for: request)
    }

    /// Makes `desired` the requests of the preload window, each with its distance from the view.
    func prefetch(_ desired: [DisplayImageRequest: CGFloat]) {
        for load in loads.values { load.prefetchDistance = desired[load.request] }
        guard desired.keys != preloadWindow.keys else { return }
        for (request, distance) in desired where preloadWindow[request] == nil && availableImage(for: request) == nil {
            listedLoad(for: request).prefetchDistance = distance
        }
        preloadWindow = desired
        releaseOffMain(exchange(&prefetched, with: prefetched.filter { desired[$0.key] != nil }))
    }

    /// Cancels the loads nothing wants any more, and starts those in view and the nearest few others.
    func updateLoads() {
        guard let provider else { return }
        var offscreenCount = 0
        var waiting: [(load: DisplayImageLoad, priority: DisplayImagePriority, distance: CGFloat)] = []
        for load in loads.values {
            guard let (priority, distance) = load.demand else {
                load.task?.cancel()
                loads[load.request] = nil
                continue
            }
            if load.task == nil {
                waiting.append((load, priority, distance))
            } else {
                if priority != load.priority { provider.updatePriority(priority, for: load.request) }
                if priority != .visible { offscreenCount += 1 }
            }
            load.priority = priority
        }
        // Mostly none can start, and then this is quicker than sorting them.
        if offscreenCount >= Self.maxConcurrentOffscreenLoads { waiting.removeAll { $0.priority != .visible } }
        waiting.sort { ($1.priority, $0.distance) < ($0.priority, $1.distance) }
        for (load, priority, _) in waiting {
            if priority != .visible {
                guard offscreenCount < Self.maxConcurrentOffscreenLoads else { break }
                offscreenCount += 1
            }
            start(load, provider: provider)
        }
    }

    func releaseOffscreen() {
        prefetch([:])
        updateLoads()
        pruneLiveImages()
        DisplayImageLayer.discardRetiredImages()
    }

    func tearDown() {
        for load in loads.values {
            for layer in load.layers { layer.load = nil }
        }
        releaseOffscreen()
        liveImages.removeAll()
    }

    private func listedLoad(for request: DisplayImageRequest) -> DisplayImageLoad {
        if let load = loads[request] { return load }
        let load = DisplayImageLoad(request)
        loads[request] = load
        return load
    }

    private func start(_ load: DisplayImageLoad, provider: any DisplayImageProvider) {
        let (request, priority) = (load.request, load.priority)
        load.task = Task.detached(
            executorPreference: DisplayImageExecutor.shared, priority: priority.taskPriority
        ) { [weak self, weak load] in
            // A fling can pass an image before a thread is free for it.
            guard !Task.isCancelled else { return }
            let image = await provider.loadImage(for: request, priority: priority) { [weak self, weak load] partial in
                let image = SharedCGImage(partial, for: request)
                Task { @MainActor in self?.showProgress(image, of: load) }
            }
            guard !Task.isCancelled else { return }
            await self?.finish(load, with: image.map { SharedCGImage($0, for: request) })
        }
    }

    private func showProgress(_ image: SharedCGImage, of load: DisplayImageLoad?) {
        guard let load, loads[load.request] === load else { return }
        for layer in load.layers where layer.distance < 0 && !layer.isShowingImage {
            layer.show(image, as: .placeholder)
        }
    }

    private func finish(_ load: DisplayImageLoad?, with image: SharedCGImage?) {
        // A cancelled load isn't listed any more, or another one is for the same request.
        guard let load, loads[load.request] === load else { return }
        let (request, asset) = (load.request, load.request.asset)
        loads[request] = nil
        if let image {
            noteArrival(of: image, for: request)
            if load.prefetchDistance != nil { prefetched[request] = image }
        }
        for layer in load.layers {
            layer.load = nil
            if let image {
                layer.show(image, as: .loaded(asset), fades: layer.distance < 0 && !layer.isShowingImage)
            } else if layer.isShowingImage, let shown = layer.image?.cgImage {
                // No sharper image came, so the one shown answers this request too.
                layer.show(SharedCGImage(shown, for: request), as: layer.state)
            } else {
                layer.show(layer.image, as: .failed(asset))
            }
        }
        updateLoads()
        reportArrivals()
    }

    /// Comes last, as the app can change the list.
    func reportArrivals() {
        for (key, size) in exchange(&arrivals, with: [:]) { controller?.onImageLoad?(key, size) }
    }

    /// An image that is good enough for `request` and needs no loading.
    private func availableImage(for request: DisplayImageRequest) -> SharedCGImage? {
        let live = liveImages[request.asset]?.image.flatMap { $0.covers(request) ? $0 : nil }
        guard let image = live ?? provider?.cachedImage(for: request).map({ SharedCGImage($0, for: request) }) else { return nil }
        noteArrival(of: image, for: request)
        return image
    }

    /// Lets other slots use `image`, and the app know of it.
    private func noteArrival(of image: SharedCGImage, for request: DisplayImageRequest) {
        arrivals[request.key] = CGSize(width: image.cgImage.width, height: image.cgImage.height)
        if liveImages.count >= liveImagesPruneAt { pruneLiveImages() }
        if liveImages[request.asset]?.image?.covers(request) != true {
            liveImages[request.asset] = WeakImage(image: image)
        }
    }

    private func pruneLiveImages() {
        liveImages = liveImages.filter { $0.value.image != nil }
        liveImagesPruneAt = max(256, liveImages.count * 2)
    }
}

extension CGRect {
    /// How far above or below `other` this is. Negative where they overlap, and lowest for what starts highest.
    func verticalDistance(to other: CGRect) -> CGFloat {
        maxY > other.minY ? minY - other.maxY : other.minY - maxY
    }
}
