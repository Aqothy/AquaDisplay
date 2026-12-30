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
        guard let image = images.object(forKey: Key(request.asset)), image.covers(request) else { return nil }
        return image.cgImage
    }

    /// Keeps `image`, which was decoded for `request`, unless a larger one of the same picture is there.
    public func insert(_ image: CGImage, for request: DisplayImageRequest) {
        // The picture has no more pixels than these.
        let isWhole =
            CGFloat(image.width) < request.targetPixelSize.width && CGFloat(image.height) < request.targetPixelSize.height
        let (key, new) = (Key(request.asset), SharedCGImage(image, for: request, isFullResolution: isWhole))
        let best = images.object(forKey: key)?.merged(with: new) ?? new
        images.setObject(best, forKey: key, cost: best.cgImage.bytesPerRow * best.cgImage.height)
    }

    public func removeAll() {
        images.removeAllObjects()
    }
}
