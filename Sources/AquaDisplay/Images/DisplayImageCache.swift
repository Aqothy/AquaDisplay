public import CoreGraphics
import Dispatch
import Foundation
import Synchronization

#if os(iOS)
    import UIKit
#endif

/// Opt-in thread-safe, byte-budgeted LRU memory cache for decoded `CGImage` values.
///
/// `AquaDisplay` does not force a built-in image cache so apps using Nuke, Kingfisher, SDWebImage,
/// or PINRemoteImage never pay double memory. Apps without an external image cache can use
/// `DisplayImageCache` directly inside their ``DisplayImageProvider``.
///
/// Evicted and purged images are released off the main thread so VM page teardown never hitches
/// scrolling. Automatically trims or clears on kernel memory-pressure events (macOS and iOS) and
/// UIKit memory warnings (iOS).
public final class DisplayImageCache: @unchecked Sendable {
    /// Default decoded pixel memory budget (64 MB).
    public static let defaultMaxBytes = 64 * 1024 * 1024

    // A cached bitmap at least 85% of the requested pixel size satisfies minor resizes without re-decoding.
    static let minimumSizeSatisfactionRatio: CGFloat = 0.85

    private struct CacheKey: Hashable {
        let key: DisplayImageKey
        let dynamicRange: DisplayImageDynamicRange
    }

    private final class Node {
        let cacheKey: CacheKey
        var image: CGImage
        var bytes: Int
        var isFullResolution: Bool
        var satisfiedPixelSize: CGSize
        var satisfiedContentMode: DisplayImageContentMode?
        // `nodes` owns every node; strong links would form retain cycles that `removeAll` leaks.
        unowned var prev: Node?
        unowned var next: Node?

        init(
            cacheKey: CacheKey,
            image: CGImage,
            bytes: Int,
            isFullResolution: Bool,
            satisfiedPixelSize: CGSize,
            satisfiedContentMode: DisplayImageContentMode?
        ) {
            self.cacheKey = cacheKey
            self.image = image
            self.bytes = bytes
            self.isFullResolution = isFullResolution
            self.satisfiedPixelSize = satisfiedPixelSize
            self.satisfiedContentMode = satisfiedContentMode
        }
    }

    private struct State {
        var nodes: [CacheKey: Node] = [:]
        var head: Node?
        var tail: Node?
        var totalBytes = 0
        var maxBytes: Int
    }

    private let state: Mutex<State>
    private let memoryPressureSource: any DispatchSourceMemoryPressure
    #if os(iOS)
        private var memoryWarningObserver: (any NSObjectProtocol)?
    #endif

    public var totalBytes: Int { state.withLock { $0.totalBytes } }
    public var count: Int { state.withLock { $0.nodes.count } }
    public var isEmpty: Bool { state.withLock { $0.nodes.isEmpty } }
    /// Maximum decoded pixel memory retained before least-recently-used entries are evicted.
    public var maxBytes: Int {
        get { state.withLock { $0.maxBytes } }
        set {
            let clamped = max(0, newValue)
            let evicted = state.withLock { st -> [CGImage] in
                st.maxBytes = clamped
                return Self.trim(&st, to: clamped)
            }
            releaseOffMain(consume evicted)
        }
    }

    public init(maxBytes: Int = defaultMaxBytes) {
        state = Mutex(State(maxBytes: max(0, maxBytes)))
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .global(qos: .utility))
        memoryPressureSource = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if source.data.contains(.critical) {
                self.removeAll()
            } else if source.data.contains(.warning) {
                self.trimToHalf()
            }
        }
        source.resume()
        #if os(iOS)
            memoryWarningObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.removeAll()
            }
        #endif
    }

    deinit {
        memoryPressureSource.cancel()
        #if os(iOS)
            if let observer = memoryWarningObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        #endif
    }

    /// Returns a cached image matching `request`'s key and dynamic range whose pixel size is large
    /// enough for `request` (or marked full-resolution), or `nil` on miss.
    public func image(for request: DisplayImageRequest) -> CGImage? {
        let cacheKey = CacheKey(key: request.key, dynamicRange: request.dynamicRange)
        return state.withLock { st in
            guard let node = st.nodes[cacheKey] else { return nil }
            guard Self.nodeSatisfies(node, request: request) else { return nil }
            Self.moveToHead(node, in: &st)
            return node.image
        }
    }

    /// Returns the cached image for `key` and `dynamicRange` regardless of target dimensions.
    public func image(
        for key: DisplayImageKey, dynamicRange: DisplayImageDynamicRange = .standard
    ) -> CGImage? {
        let cacheKey = CacheKey(key: key, dynamicRange: dynamicRange)
        return state.withLock { st in
            guard let node = st.nodes[cacheKey] else { return nil }
            Self.moveToHead(node, in: &st)
            return node.image
        }
    }

    /// Stores `image` decoded for `request`, automatically tracking the satisfied target size and
    /// full-resolution ceiling so small or panoramic images hit on scroll-back without re-decoding.
    public func insert(
        _ image: CGImage,
        for request: DisplayImageRequest,
        isFullResolution: Bool = false
    ) {
        let inferredFullResolution =
            isFullResolution
            || request.contentMode == .center
            || (image.width < request.pixelWidth && image.height < request.pixelHeight)
        insertEntry(
            image,
            for: request.key,
            dynamicRange: request.dynamicRange,
            isFullResolution: inferredFullResolution,
            satisfiedPixelSize: request.targetPixelSize,
            satisfiedContentMode: request.contentMode)
    }

    /// Stores `image` for `key` and `dynamicRange`, evicting least-recently-used entries off-main
    /// if the byte budget is exceeded.
    ///
    /// Pass `isFullResolution: true` when `image` was decoded at its source natural resolution so
    /// larger future requests reuse it without re-decoding.
    public func insert(
        _ image: CGImage,
        for key: DisplayImageKey,
        dynamicRange: DisplayImageDynamicRange = .standard,
        isFullResolution: Bool = false
    ) {
        insertEntry(
            image,
            for: key,
            dynamicRange: dynamicRange,
            isFullResolution: isFullResolution,
            satisfiedPixelSize: .zero,
            satisfiedContentMode: nil)
    }

    /// Removes any cached entries for `key` across all dynamic ranges.
    public func removeImage(for key: DisplayImageKey) {
        let evicted = state.withLock { st -> [CGImage] in
            var dropped: [CGImage] = []
            for range in DisplayImageDynamicRange.allCases {
                let cacheKey = CacheKey(key: key, dynamicRange: range)
                if let node = st.nodes.removeValue(forKey: cacheKey) {
                    Self.unlink(node, in: &st)
                    st.totalBytes -= node.bytes
                    dropped.append(node.image)
                }
            }
            return dropped
        }
        releaseOffMain(consume evicted)
    }

    /// Evicts all cached images, releasing their pixel buffers off the main thread.
    public func removeAll() {
        let evicted = state.withLock { st -> [CGImage] in
            let images = st.nodes.values.map(\.image)
            st.nodes.removeAll(keepingCapacity: false)
            st.head = nil
            st.tail = nil
            st.totalBytes = 0
            return images
        }
        releaseOffMain(consume evicted)
    }

    static func byteCost(of image: CGImage) -> Int {
        max(1, image.bytesPerRow * image.height)
    }

    static func satisfies(
        pixelWidth: Int, pixelHeight: Int, targetPixelSize: CGSize,
        contentMode: DisplayImageContentMode
    ) -> Bool {
        let iw = CGFloat(pixelWidth)
        let ih = CGFloat(pixelHeight)
        guard iw > 0, ih > 0 else { return false }
        let reqW = targetPixelSize.width * minimumSizeSatisfactionRatio
        let reqH = targetPixelSize.height * minimumSizeSatisfactionRatio
        switch contentMode {
        case .aspectFill, .fill:
            return iw >= reqW && ih >= reqH
        case .aspectFit:
            return iw >= reqW || ih >= reqH
        case .center:
            // Non-full-resolution bitmaps never satisfy `.center`, which expects native pixel scale.
            return false
        }
    }

    private func insertEntry(
        _ image: CGImage,
        for key: DisplayImageKey,
        dynamicRange: DisplayImageDynamicRange,
        isFullResolution: Bool,
        satisfiedPixelSize: CGSize,
        satisfiedContentMode: DisplayImageContentMode?
    ) {
        let cost = Self.byteCost(of: image)
        let cacheKey = CacheKey(key: key, dynamicRange: dynamicRange)
        let evicted = state.withLock { st -> [CGImage] in
            guard cost <= st.maxBytes else { return [] }
            var dropped: [CGImage] = []
            if let existing = st.nodes[cacheKey] {
                let existingPixels = existing.image.width * existing.image.height
                let newPixels = image.width * image.height
                if !isFullResolution, existing.isFullResolution || existingPixels > newPixels {
                    Self.moveToHead(existing, in: &st)
                    return []
                }
                dropped.append(existing.image)
                st.totalBytes -= existing.bytes
                existing.image = image
                existing.bytes = cost
                existing.isFullResolution = isFullResolution
                existing.satisfiedPixelSize = satisfiedPixelSize
                existing.satisfiedContentMode = satisfiedContentMode
                st.totalBytes += cost
                Self.moveToHead(existing, in: &st)
            } else {
                let node = Node(
                    cacheKey: cacheKey,
                    image: image,
                    bytes: cost,
                    isFullResolution: isFullResolution,
                    satisfiedPixelSize: satisfiedPixelSize,
                    satisfiedContentMode: satisfiedContentMode)
                st.nodes[cacheKey] = node
                st.totalBytes += cost
                Self.insertAtHead(node, in: &st)
            }
            dropped.append(contentsOf: Self.trim(&st, to: st.maxBytes))
            return dropped
        }
        releaseOffMain(consume evicted)
    }

    private func trimToHalf() {
        let evicted = state.withLock { st -> [CGImage] in
            Self.trim(&st, to: st.maxBytes / 2)
        }
        releaseOffMain(consume evicted)
    }

    private static func nodeSatisfies(_ node: Node, request: DisplayImageRequest) -> Bool {
        if node.isFullResolution { return true }
        if request.contentMode != .center,
            node.satisfiedContentMode == request.contentMode,
            node.satisfiedPixelSize.width >= request.targetPixelSize.width * minimumSizeSatisfactionRatio,
            node.satisfiedPixelSize.height >= request.targetPixelSize.height * minimumSizeSatisfactionRatio
        {
            return true
        }
        return satisfies(
            pixelWidth: node.image.width, pixelHeight: node.image.height,
            targetPixelSize: request.targetPixelSize, contentMode: request.contentMode)
    }

    private static func insertAtHead(_ node: Node, in st: inout State) {
        node.prev = nil
        node.next = st.head
        st.head?.prev = node
        st.head = node
        if st.tail == nil { st.tail = node }
    }

    private static func unlink(_ node: Node, in st: inout State) {
        let prev = node.prev
        let next = node.next
        if let prev { prev.next = next } else { st.head = next }
        if let next { next.prev = prev } else { st.tail = prev }
        node.prev = nil
        node.next = nil
    }

    private static func moveToHead(_ node: Node, in st: inout State) {
        guard st.head !== node else { return }
        unlink(node, in: &st)
        insertAtHead(node, in: &st)
    }

    private static func trim(_ st: inout State, to limit: Int) -> [CGImage] {
        var dropped: [CGImage] = []
        while st.totalBytes > limit, let tail = st.tail {
            st.nodes.removeValue(forKey: tail.cacheKey)
            unlink(tail, in: &st)
            st.totalBytes -= tail.bytes
            dropped.append(tail.image)
        }
        return dropped
    }
}
