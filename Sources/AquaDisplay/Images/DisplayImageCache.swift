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

    private final class Node {
        let asset: DisplayImageAsset
        var image: SharedCGImage
        // `nodes` owns every node; strong links would form retain cycles that `removeAll` leaks.
        unowned var prev: Node?
        unowned var next: Node?

        init(asset: DisplayImageAsset, image: SharedCGImage) {
            self.asset = asset
            self.image = image
        }

        var bytes: Int { DisplayImageCache.byteCost(of: image.cgImage) }
    }

    private struct State {
        var nodes: [DisplayImageAsset: Node] = [:]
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
            state.withLock { $0.maxBytes = newValue }
            trim(to: newValue)
        }
    }

    public init(maxBytes: Int = defaultMaxBytes) {
        state = Mutex(State(maxBytes: maxBytes))
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .global(qos: .utility))
        memoryPressureSource = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.trim(to: source.data.contains(.critical) ? 0 : self.maxBytes / 2)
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
        image(for: request.asset) { $0.covers(request) }
    }

    /// Returns the cached image for `key` and `dynamicRange` regardless of target dimensions.
    public func image(
        for key: DisplayImageKey, dynamicRange: DisplayImageDynamicRange = .standard
    ) -> CGImage? {
        image(for: DisplayImageAsset(key: key, dynamicRange: dynamicRange)) { _ in true }
    }

    private func image(for asset: DisplayImageAsset, if isUsable: (SharedCGImage) -> Bool) -> CGImage? {
        state.withLock { st in
            guard let node = st.nodes[asset], isUsable(node.image) else { return nil }
            Self.moveToHead(node, in: &st)
            return node.image.cgImage
        }
    }

    /// Stores `image` decoded for `request`, automatically tracking the satisfied target size and
    /// full-resolution ceiling so small or panoramic images hit on scroll-back without re-decoding.
    public func insert(
        _ image: CGImage,
        for request: DisplayImageRequest,
        isFullResolution: Bool = false
    ) {
        let isSmaller =
            CGFloat(image.width) < request.targetPixelSize.width
            && CGFloat(image.height) < request.targetPixelSize.height
        insert(
            SharedCGImage(image, for: request, isFullResolution: isFullResolution || isSmaller), for: request.asset)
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
        insert(
            SharedCGImage(image, isFullResolution: isFullResolution),
            for: DisplayImageAsset(key: key, dynamicRange: dynamicRange))
    }

    private func insert(_ image: SharedCGImage, for asset: DisplayImageAsset) {
        let released = state.withLock { st -> [SharedCGImage] in
            // One image over the whole budget would only push out all others.
            guard Self.byteCost(of: image.cgImage) <= st.maxBytes else { return [] }
            var released: [SharedCGImage] = []
            if let node = st.nodes[asset] {
                let old = node.image
                st.totalBytes -= node.bytes
                node.image = old.merged(with: image)
                st.totalBytes += node.bytes
                Self.moveToHead(node, in: &st)
                if old.cgImage !== node.image.cgImage { released.append(old) }
            } else {
                let node = Node(asset: asset, image: image)
                st.nodes[asset] = node
                st.totalBytes += node.bytes
                Self.insertAtHead(node, in: &st)
            }
            Self.evict(to: st.maxBytes, in: &st, into: &released)
            return released
        }
        releaseOffMain(consume released)
    }

    /// Removes any cached entries for `key` across all dynamic ranges.
    public func removeImage(for key: DisplayImageKey) {
        let removed = state.withLock { st in
            DisplayImageDynamicRange.allCases.compactMap { range in
                st.nodes[DisplayImageAsset(key: key, dynamicRange: range)].map { Self.remove($0, from: &st) }
            }
        }
        releaseOffMain(consume removed)
    }

    /// Evicts all cached images, releasing their pixel buffers off the main thread.
    public func removeAll() {
        trim(to: 0)
    }

    static func byteCost(of image: CGImage) -> Int {
        max(1, image.bytesPerRow * image.height)
    }

    private func trim(to limit: Int) {
        let evicted = state.withLock { st in
            var evicted: [SharedCGImage] = []
            Self.evict(to: limit, in: &st, into: &evicted)
            return evicted
        }
        releaseOffMain(consume evicted)
    }

    private static func evict(to limit: Int, in st: inout State, into evicted: inout [SharedCGImage]) {
        while st.totalBytes > limit, let tail = st.tail { evicted.append(Self.remove(tail, from: &st)) }
    }

    private static func remove(_ node: Node, from st: inout State) -> SharedCGImage {
        st.nodes[node.asset] = nil
        unlink(node, in: &st)
        st.totalBytes -= node.bytes
        return node.image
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
}
