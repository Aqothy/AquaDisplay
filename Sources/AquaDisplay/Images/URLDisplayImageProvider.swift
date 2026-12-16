public import CoreGraphics
public import Foundation
import Synchronization

/// Zero-dependency, opt-in ``DisplayImageProvider`` backed by `URLSession`, a dedicated disk
/// `URLCache`, ``DisplayImageDecoder``, and ``DisplayImageCache``.
///
/// Decodes downloaded bytes (and local `file:` URLs) off the main thread into zero-copy
/// `IOSurface`-backed `CGImage`s, honors `URLSessionTask` priority elevation as items scroll into
/// view, and cancels in-flight downloads when items scroll offscreen.
///
/// Use ``shared`` for a one-line drop-in setup, or create a custom instance with a configured
/// `URLSession` or `requestBuilder` for authentication headers or CDN sizing parameters. Apps
/// already using Nuke, Kingfisher, SDWebImage, or PINRemoteImage should bridge their own pipeline
/// to ``DisplayImageProvider`` directly to avoid double caching.
public final class URLDisplayImageProvider: DisplayImageProvider, @unchecked Sendable {
    public static let defaultDiskCacheBytes = 256 * 1024 * 1024
    public static let defaultMemoryCacheBytes = DisplayImageCache.defaultMaxBytes
    public static let defaultMaxDataBytes = 50 * 1024 * 1024

    public static let shared = URLDisplayImageProvider()

    public let cache: DisplayImageCache

    // Holds a load's `URLSessionTask` so ``updatePriority(_:for:)`` can re-prioritize it, and
    // cancels responses over `maxBytes` as they arrive instead of buffering them whole.
    private final class TaskTracker: NSObject, URLSessionTaskDelegate, Sendable {
        private let maxBytes: Int?
        private let state: Mutex<(priority: Float, task: URLSessionTask?, sizeObservation: NSKeyValueObservation?)>

        init(priority: Float, maxBytes: Int?) {
            self.maxBytes = maxBytes
            state = Mutex((priority, nil, nil))
        }

        func setPriority(_ priority: Float) {
            state.withLock { st in
                st.priority = priority
                st.task?.priority = priority
            }
        }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            // The async `data(for:)` API sends no data callbacks, but task byte counts are KVO-observable.
            let sizeObservation = maxBytes.map { limit in
                task.observe(\.countOfBytesReceived) { task, _ in
                    if max(task.countOfBytesReceived, task.countOfBytesExpectedToReceive) > Int64(limit) {
                        task.cancel()
                    }
                }
            }
            state.withLock { st in
                st.task = task
                st.sizeObservation = sizeObservation
                task.priority = st.priority
            }
        }
    }

    private let session: URLSession
    private let ownsSession: Bool
    private let decoderOptions: DisplayImageDecoder.Options
    private let requestBuilder: @Sendable (DisplayImageRequest) -> URLRequest?
    private let trackers = Mutex<[DisplayImageRequest: [TaskTracker]]>([:])

    /// Creates a provider with a dedicated `URLSession`, disk-only `URLCache`, and decoded
    /// ``DisplayImageCache``.
    public convenience init(
        memoryCacheBytes: Int = defaultMemoryCacheBytes,
        diskCacheBytes: Int = defaultDiskCacheBytes,
        decoderOptions: DisplayImageDecoder.Options = DisplayImageDecoder.Options(
            maxDataBytes: defaultMaxDataBytes),
        requestBuilder: (@Sendable (DisplayImageRequest) -> URLRequest?)? = nil
    ) {
        let config = URLSessionConfiguration.default
        // Memory caching is owned by `DisplayImageCache` (decoded `IOSurface`-backed bitmaps),
        // so `URLCache` keeps 0 bytes in RAM and uses disk storage only for encoded HTTP responses.
        config.urlCache = Self.makeDiskCache(diskCapacity: max(0, diskCacheBytes))
        config.requestCachePolicy = .useProtocolCachePolicy
        let session = URLSession(configuration: config)
        self.init(
            session: session,
            ownsSession: true,
            cache: DisplayImageCache(maxBytes: memoryCacheBytes),
            decoderOptions: decoderOptions,
            requestBuilder: requestBuilder)
    }

    /// Creates a provider using a caller-supplied `URLSession` and ``DisplayImageCache``.
    public convenience init(
        session: URLSession,
        cache: DisplayImageCache = DisplayImageCache(),
        decoderOptions: DisplayImageDecoder.Options = DisplayImageDecoder.Options(
            maxDataBytes: defaultMaxDataBytes),
        requestBuilder: (@Sendable (DisplayImageRequest) -> URLRequest?)? = nil
    ) {
        self.init(
            session: session,
            ownsSession: false,
            cache: cache,
            decoderOptions: decoderOptions,
            requestBuilder: requestBuilder)
    }

    private init(
        session: URLSession,
        ownsSession: Bool,
        cache: DisplayImageCache,
        decoderOptions: DisplayImageDecoder.Options,
        requestBuilder: (@Sendable (DisplayImageRequest) -> URLRequest?)?
    ) {
        self.session = session
        self.ownsSession = ownsSession
        self.cache = cache
        self.decoderOptions = decoderOptions
        self.requestBuilder = requestBuilder ?? Self.defaultRequestBuilder
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    /// Clears both the decoded memory cache and the underlying `URLSession` disk cache.
    public func clearCaches() {
        cache.removeAll()
        session.configuration.urlCache?.removeAllCachedResponses()
    }

    @MainActor public func cachedImage(for request: DisplayImageRequest) -> CGImage? {
        cache.image(for: request)
    }

    public func loadImage(
        for request: DisplayImageRequest, priority: DisplayImagePriority
    ) async -> CGImage? {
        if let hit = cache.image(for: request) { return hit }
        guard let urlRequest = requestBuilder(request), let url = urlRequest.url else { return nil }
        let decoded: CGImage?
        if url.isFileURL {
            decoded = try? DisplayImageDecoder.decode(url: url, for: request, options: decoderOptions)
        } else {
            let tracker = TaskTracker(
                priority: Self.urlSessionPriority(for: priority), maxBytes: decoderOptions.maxDataBytes)
            trackers.withLock { $0[request, default: []].append(tracker) }
            defer {
                trackers.withLock { table in
                    table[request]?.removeAll { $0 === tracker }
                    if table[request]?.isEmpty == true { table[request] = nil }
                }
            }
            guard let (data, response) = try? await session.data(for: urlRequest, delegate: tracker),
                (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                !Task.isCancelled
            else { return nil }
            decoded = try? DisplayImageDecoder.decode(data: data, for: request, options: decoderOptions)
        }
        guard !Task.isCancelled, let decoded else { return nil }
        cache.insert(decoded, for: request)
        return decoded
    }

    @MainActor public func updatePriority(
        _ priority: DisplayImagePriority, for request: DisplayImageRequest
    ) {
        let urlPriority = Self.urlSessionPriority(for: priority)
        for tracker in trackers.withLock({ $0[request] ?? [] }) { tracker.setPriority(urlPriority) }
    }

    private static func defaultRequestBuilder(_ request: DisplayImageRequest) -> URLRequest? {
        guard let url = URL(string: request.key.rawValue),
            let scheme = url.scheme?.lowercased(),
            scheme == "https" || scheme == "http" || scheme == "file"
        else { return nil }
        return URLRequest(url: url)
    }

    private static func urlSessionPriority(for priority: DisplayImagePriority) -> Float {
        switch priority {
        case .visible: URLSessionTask.highPriority
        case .nearby: URLSessionTask.defaultPriority
        case .prefetch: URLSessionTask.lowPriority
        }
    }

    private static func makeDiskCache(diskCapacity: Int) -> URLCache {
        guard diskCapacity > 0,
            let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else {
            return URLCache(memoryCapacity: 0, diskCapacity: 0)
        }
        let directory = cachesDir.appendingPathComponent("AquaDisplayImageCache", isDirectory: true)
        return URLCache(memoryCapacity: 0, diskCapacity: diskCapacity, directory: directory)
    }
}
