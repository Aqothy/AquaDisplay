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

    /// A download, as urgent as the most urgent request that waits for it.
    private struct Download {
        let tracker: TaskTracker
        let task: Task<Data?, Never>
        var waiting: [UUID: (request: DisplayImageRequest, priority: DisplayImagePriority)] = [:] {
            didSet { if let priority = waiting.values.map(\.priority).max() { tracker.setPriority(priority) } }
        }
    }

    // Holds a load's `URLSessionTask` so ``updatePriority(_:for:)`` can re-prioritize it, and
    // cancels responses over `maxBytes` as they arrive instead of buffering them whole.
    private final class TaskTracker: NSObject, URLSessionTaskDelegate, Sendable {
        private let maxBytes: Int?
        private let state = Mutex<
            (priority: Float, task: URLSessionTask?, sizeObservation: NSKeyValueObservation?)
        >((URLSessionTask.lowPriority, nil, nil))

        init(maxBytes: Int?) {
            self.maxBytes = maxBytes
        }

        func setPriority(_ priority: DisplayImagePriority) {
            let priority =
                switch priority {
                case .visible: URLSessionTask.highPriority
                case .nearby: URLSessionTask.defaultPriority
                case .prefetch: URLSessionTask.lowPriority
                }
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
    private let downloads = Mutex<[URLRequest: Download]>([:])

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
        config.urlCache = URLCache(
            memoryCapacity: 0, diskCapacity: diskCacheBytes,
            directory: .cachesDirectory.appending(path: "AquaDisplayImageCache", directoryHint: .isDirectory))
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
        self.requestBuilder = requestBuilder ?? { URL(string: $0.key.rawValue).map { URLRequest(url: $0) } }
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
            guard let data = await data(for: urlRequest, wantedBy: request, priority: priority), !Task.isCancelled
            else { return nil }
            decoded = try? DisplayImageDecoder.decode(data: data, for: request, options: decoderOptions)
        }
        // Kept even if the slot is gone by now: the work is done, and the reader may come back.
        guard let decoded else { return nil }
        cache.insert(decoded, for: request)
        return decoded
    }

    @MainActor public func updatePriority(
        _ priority: DisplayImagePriority, for request: DisplayImageRequest
    ) {
        downloads.withLock { downloads in
            for (key, download) in downloads {
                for (id, waiting) in download.waiting where waiting.request == request {
                    downloads[key]?.waiting[id]?.priority = priority
                }
            }
        }
    }

    /// How many requests wait for a download.
    var waitingCount: Int { downloads.withLock { $0.values.reduce(0) { $0 + $1.waiting.count } } }

    /// Downloads `urlRequest` once for all the requests that want it at the same time.
    private func data(
        for urlRequest: URLRequest, wantedBy request: DisplayImageRequest, priority: DisplayImagePriority
    ) async -> Data? {
        let id = UUID()
        let download = downloads.withLock { downloads in
            var download = downloads[urlRequest] ?? startDownload(urlRequest)
            download.waiting[id] = (request, priority)
            downloads[urlRequest] = download
            return download
        }
        return await withTaskCancellationHandler {
            await download.task.value
        } onCancel: {
            downloads.withLock { downloads in
                guard downloads[urlRequest]?.waiting.removeValue(forKey: id) != nil,
                    downloads[urlRequest]?.waiting.isEmpty == true
                else { return }
                downloads[urlRequest] = nil
                download.task.cancel()
            }
        }
    }

    private func startDownload(_ urlRequest: URLRequest) -> Download {
        let tracker = TaskTracker(maxBytes: decoderOptions.maxDataBytes)
        let task = Task {
            let data = await fetch(urlRequest, tracker: tracker)
            downloads.withLock { if $0[urlRequest]?.tracker === tracker { $0[urlRequest] = nil } }
            return data
        }
        return Download(tracker: tracker, task: task)
    }

    private func fetch(_ urlRequest: URLRequest, tracker: TaskTracker) async -> Data? {
        guard let (data, response) = try? await session.data(for: urlRequest, delegate: tracker),
            (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 200)
        else { return nil }
        return data
    }
}
