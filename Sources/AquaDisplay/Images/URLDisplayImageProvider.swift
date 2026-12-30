public import CoreGraphics
public import Foundation

/// Loads images whose keys are URLs with `URLSession`, which also keeps them on disk as their server allows.
///
/// For other keys, signed requests, or an image library, write a ``DisplayImageProvider``, which is as short.
public final class URLDisplayImageProvider: DisplayImageProvider {
    private let session: URLSession
    private let cache: DisplayImageCache

    public init(session: URLSession = .shared, cache: DisplayImageCache = DisplayImageCache()) {
        self.session = session
        self.cache = cache
    }

    @MainActor public func cachedImage(for request: DisplayImageRequest) -> CGImage? { cache.image(for: request) }

    public func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage? {
        guard let url = URL(string: request.key.rawValue), let (data, response) = try? await session.data(from: url),
            (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
            let image = try? DisplayImageDecoder.decode(data: data, for: request)
        else { return nil }
        cache.insert(image, for: request)
        return image
    }
}
