public import CoreGraphics
import Foundation

/// Decoded images in memory, for apps that don't bring a cache of their own in their ``DisplayImageProvider``.
///
/// `NSCache` lets go of those not used for the longest time, and of more when the system runs low on memory.
public final class DisplayImageCache: @unchecked Sendable {
    private final class Key: NSObject {
        let asset: DisplayImageAsset

        init(_ asset: DisplayImageAsset) { self.asset = asset }

        override var hash: Int { asset.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? Key)?.asset == asset }
    }

    // It can be used from any thread.
    private let images = NSCache<Key, SharedCGImage>()

    /// Holds about `maxBytes` of pixels.
    public init(maxBytes: Int = 64 * 1024 * 1024) {
        images.totalCostLimit = maxBytes
    }

    /// The image kept for `request`, or `nil` if there is none, or decoding it again would look better.
    public func image(for request: DisplayImageRequest) -> CGImage? {
        images.object(forKey: Key(request.asset)).flatMap { $0.covers(request) ? $0.cgImage : nil }
    }

    /// Keeps `image`, which was decoded for `request`, unless one is there that is good enough for that.
    public func insert(_ image: CGImage, for request: DisplayImageRequest) {
        guard self.image(for: request) == nil else { return }
        images.setObject(
            SharedCGImage(image, for: request), forKey: Key(request.asset), cost: image.bytesPerRow * image.height)
    }

    public func removeAll() {
        images.removeAllObjects()
    }
}
