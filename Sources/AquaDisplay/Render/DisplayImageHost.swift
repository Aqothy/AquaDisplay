import CoreGraphics
import Foundation

/// One request to the provider, for all the slots that wait for it.
@MainActor
final class DisplayImageLoad {
    let request: DisplayImageRequest
    var layers: [DisplayImageLayer] = []
    /// How far its item is from the view, while that is in the preload window.
    var prefetchDistance: CGFloat?
    var task: Task<Void, Never>?

    init(_ request: DisplayImageRequest) {
        self.request = request
    }

    /// How far from the view the nearest slot that wants it is, negative in view, or `nil` if none does.
    var distance: CGFloat? { layers.lazy.map(\.distance).min() ?? prefetchDistance }
    var priority: DisplayImagePriority { (distance ?? 0) < 0 ? .visible : .prefetch }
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
    // A fling past hundreds of uncached images would else decode them all at once. `.visible` loads have no limit.
    static let maxConcurrentOffscreenLoads = 4

    private(set) var provider: (any DisplayImageProvider)?
    weak var controller: DisplayController?
    private var arrivals: [DisplayImageKey: CGSize] = [:]
    private(set) var loads: [DisplayImageRequest: DisplayImageLoad] = [:]
    /// What was wanted for rows near the view before. It arrived, failed, or is on its way.
    private var preloadWindow: Set<DisplayImageRequest> = []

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
        for (request, distance) in desired where !preloadWindow.contains(request) && availableImage(for: request) == nil {
            listedLoad(for: request).prefetchDistance = distance
        }
        preloadWindow = Set(desired.keys)
    }

    /// Cancels the loads nothing wants any more, and starts those in view and the nearest few others.
    func updateLoads() {
        guard let provider else { return }
        var offscreenCount = loads.values.count { $0.task != nil && $0.priority != .visible }
        var waiting: [(load: DisplayImageLoad, distance: CGFloat)] = []
        for load in loads.values {
            if let distance = load.distance {
                // Mostly none out of view can start, and then this is quicker than sorting them.
                if load.task == nil, distance < 0 || offscreenCount < Self.maxConcurrentOffscreenLoads {
                    waiting.append((load, distance))
                }
            } else {
                load.task?.cancel()
                loads[load.request] = nil
            }
        }
        waiting.sort { $0.distance < $1.distance }
        for (load, distance) in waiting {
            if distance >= 0 {
                guard offscreenCount < Self.maxConcurrentOffscreenLoads else { break }
                offscreenCount += 1
            }
            start(load, provider: provider)
        }
    }

    func releaseOffscreen() {
        prefetch([:])
        updateLoads()
    }

    func tearDown() {
        for load in loads.values {
            for layer in load.layers { layer.load = nil }
        }
        releaseOffscreen()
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
            executorPreference: DisplayImageExecutor.shared, priority: priority == .visible ? .userInitiated : .utility
        ) { [weak self, weak load] in
            // A fling can pass an image before a thread is free for it.
            guard !Task.isCancelled else { return }
            let image = await provider.loadImage(for: request, priority: priority)
            guard !Task.isCancelled else { return }
            await self?.finish(load, with: image.map { SharedCGImage($0, for: request) })
        }
    }

    private func finish(_ load: DisplayImageLoad?, with image: SharedCGImage?) {
        // A cancelled load isn't listed any more, or another one is for the same request.
        guard let load, loads[load.request] === load else { return }
        let (request, asset) = (load.request, load.request.asset)
        loads[request] = nil
        if let image { noteArrival(of: image, for: request) }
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
        guard let image = provider?.cachedImage(for: request).map({ SharedCGImage($0, for: request) }) else { return nil }
        noteArrival(of: image, for: request)
        return image
    }

    private func noteArrival(of image: SharedCGImage, for request: DisplayImageRequest) {
        arrivals[request.key] = CGSize(width: image.cgImage.width, height: image.cgImage.height)
    }
}

extension CGRect {
    /// How far above or below `other` this is. Negative where they overlap, and lowest for what starts highest.
    func verticalDistance(to other: CGRect) -> CGFloat {
        maxY > other.minY ? minY - other.maxY : other.minY - maxY
    }
}
