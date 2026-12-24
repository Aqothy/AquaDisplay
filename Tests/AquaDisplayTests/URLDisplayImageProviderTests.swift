import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import AquaDisplay

struct URLDisplayImageProviderTests {
    private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
        enum Failure {
            case status(Int)
            case error(URLError.Code)
        }

        struct Response {
            let statusCode: Int
            let data: Data
            let headers: [String: String]
        }

        struct State {
            var responses: [URL: Response] = [:]
            /// What the next requests get instead of the response.
            var failures: [URL: [Failure]] = [:]
            var requestCounts: [URL: Int] = [:]
            var capturedHeaders: [URL: [String: String]] = [:]
            var holdURLs: Set<URL> = []
            var cancelledURLs: [URL] = []
            var heldProtocols: [URL: [StubURLProtocol]] = [:]
            var unfinishedURLs: Set<URL> = []
        }

        static let state = Mutex(State())

        override static func canInit(with request: URLRequest) -> Bool { true }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let (response, shouldHold) = Self.state.withLock { st -> (Response?, Bool) in
                st.requestCounts[url, default: 0] += 1
                st.capturedHeaders[url] = request.allHTTPHeaderFields ?? [:]
                if st.holdURLs.contains(url) {
                    st.heldProtocols[url, default: []].append(self)
                    return (nil, true)
                }
                return (st.responses[url], false)
            }
            if shouldHold { return }
            let failure = Self.state.withLock { st in
                st.failures[url]?.isEmpty == false ? st.failures[url]?.removeFirst() : nil
            }
            switch failure {
            case .error(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
            case .status(let code): deliver(Response(statusCode: code, data: Data(), headers: [:]), for: url)
            case nil: deliver(response, for: url)
            }
        }

        override func stopLoading() {
            guard let url = request.url else { return }
            Self.state.withLock { st in
                st.cancelledURLs.append(url)
                st.heldProtocols[url]?.removeAll { $0 === self }
            }
        }

        func deliver(_ response: Response?, for url: URL) {
            guard let response else {
                client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
                return
            }
            if let http = HTTPURLResponse(
                url: url, statusCode: response.statusCode, httpVersion: "HTTP/1.1",
                headerFields: response.headers)
            {
                client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            }
            if !response.data.isEmpty {
                client?.urlProtocol(self, didLoad: response.data)
            }
            if !Self.state.withLock({ $0.unfinishedURLs.contains(url) }) {
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        static func releaseHeld(url: URL) {
            let (held, response) = state.withLock { st -> ([StubURLProtocol], Response?) in
                let list = st.heldProtocols.removeValue(forKey: url) ?? []
                return (list, st.responses[url])
            }
            for item in held { item.deliver(response, for: url) }
        }
    }

    private func makeStubProvider(
        maxDataBytes: Int = URLDisplayImageProvider.defaultMaxDataBytes,
        requestBuilder: (@Sendable (DisplayImageRequest) -> URLRequest?)? = nil
    ) -> (provider: URLDisplayImageProvider, session: URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let provider = URLDisplayImageProvider(
            session: session,
            ownsSession: false,
            cache: DisplayImageCache(maxBytes: 16 * 1024 * 1024),
            decoderOptions: DisplayImageDecoder.Options(maxDataBytes: maxDataBytes),
            requestBuilder: requestBuilder,
            retryDelays: [.milliseconds(1), .milliseconds(2)])
        return (provider, session)
    }

    private func makePNGData(
        width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat
    ) throws -> Data {
        let image = try TestImageHelpers.makeSolidImage(width: width, height: height, r: r, g: g, b: b)
        let data = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        try #require(CGImageDestinationFinalize(dest))
        return data as Data
    }

    @Test func httpFetchDecodesCachesAndRejectsErrorsAndInvalidSchemes() async throws {
        let pngData = try makePNGData(width: 200, height: 150, r: 0.2, g: 0.6, b: 0.9)
        let okURL = try #require(URL(string: "https://example.test/http-ok-\(UUID().uuidString).png"))
        let notFoundURL = try #require(URL(string: "https://example.test/http-404-\(UUID().uuidString).png"))

        StubURLProtocol.state.withLock { st in
            st.responses[okURL] = .init(statusCode: 200, data: pngData, headers: ["Content-Type": "image/png"])
            st.responses[notFoundURL] = .init(statusCode: 404, data: pngData, headers: [:])
        }

        let (provider, session) = makeStubProvider()
        defer { session.invalidateAndCancel() }

        let request = DisplayImageRequest(
            key: DisplayImageKey(okURL), targetPixelSize: CGSize(width: 100, height: 100), scale: 1,
            contentMode: .aspectFit)
        #expect(await MainActor.run { provider.cachedImage(for: request) } == nil)

        let decoded = try #require(await provider.loadImage(for: request, priority: .visible))
        #expect(max(decoded.width, decoded.height) == 100)
        #expect(StubURLProtocol.state.withLock { $0.requestCounts[okURL] } == 1)

        // Second load & sync lookup hit the memory cache with zero additional network requests.
        let cached = await MainActor.run { provider.cachedImage(for: request) }
        #expect(cached === decoded)
        let second = await provider.loadImage(for: request, priority: .visible)
        #expect(second === decoded)
        #expect(StubURLProtocol.state.withLock { $0.requestCounts[okURL] } == 1)

        // Non-2xx HTTP status fails cleanly without caching.
        let failReq = DisplayImageRequest(
            key: DisplayImageKey(notFoundURL), targetPixelSize: CGSize(width: 100, height: 100), scale: 1)
        #expect(await provider.loadImage(for: failReq, priority: .visible) == nil)
        #expect(await MainActor.run { provider.cachedImage(for: failReq) } == nil)

        // Unsupported URL schemes are rejected cleanly.
        let badScheme = DisplayImageRequest(
            key: DisplayImageKey("ftp://example.test/img.png"),
            targetPixelSize: CGSize(width: 100, height: 100), scale: 1)
        #expect(await provider.loadImage(for: badScheme, priority: .visible) == nil)

        provider.clearCaches()
        #expect(provider.cache.isEmpty)
    }

    @Test func localFileURLAndCustomRequestBuilderWork() async throws {
        let pngData = try makePNGData(width: 120, height: 80, r: 0.8, g: 0.3, b: 0.2)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aqua-url-provider-\(UUID().uuidString).png")
        try pngData.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let customURL = try #require(URL(string: "https://example.test/custom-\(UUID().uuidString).png"))
        StubURLProtocol.state.withLock { st in
            st.responses[customURL] = .init(statusCode: 200, data: pngData, headers: [:])
        }

        let (provider, session) = makeStubProvider { req in
            guard let url = URL(string: req.key.rawValue) else { return nil }
            var urlReq = URLRequest(url: url)
            urlReq.setValue("Bearer secret-token", forHTTPHeaderField: "Authorization")
            return urlReq
        }
        defer { session.invalidateAndCancel() }

        let fileReq = DisplayImageRequest(
            key: DisplayImageKey(tmp), targetPixelSize: CGSize(width: 60, height: 60), scale: 1,
            contentMode: .aspectFit)
        let fileImage = try #require(await provider.loadImage(for: fileReq, priority: .visible))
        #expect(max(fileImage.width, fileImage.height) == 60)

        let authReq = DisplayImageRequest(
            key: DisplayImageKey(customURL), targetPixelSize: CGSize(width: 120, height: 80), scale: 1)
        let authImage = try #require(await provider.loadImage(for: authReq, priority: .visible))
        #expect(authImage.width == 120)
        let header = StubURLProtocol.state.withLock { $0.capturedHeaders[customURL]?["Authorization"] }
        #expect(header == "Bearer secret-token")
    }

    @Test func cancellationAbortsURLSessionTask() async throws {
        let pngData = try makePNGData(width: 64, height: 64, r: 0.1, g: 0.8, b: 0.3)
        let cancelURL = try #require(URL(string: "https://example.test/cancel-\(UUID().uuidString).png"))
        StubURLProtocol.state.withLock { st in
            st.holdURLs.insert(cancelURL)
            st.responses[cancelURL] = .init(statusCode: 200, data: pngData, headers: [:])
        }

        let (provider, session) = makeStubProvider()
        defer { session.invalidateAndCancel() }

        let cancelReq = DisplayImageRequest(
            key: DisplayImageKey(cancelURL), targetPixelSize: CGSize(width: 64, height: 64), scale: 1)
        let loadTask = Task {
            await provider.loadImage(for: cancelReq, priority: .nearby)
        }
        try await TestImageHelpers.waitUntil {
            StubURLProtocol.state.withLock { $0.requestCounts[cancelURL] == 1 }
        }
        let heldTask = StubURLProtocol.state.withLock { $0.heldProtocols[cancelURL]?.first?.task }
        #expect(heldTask?.priority == URLSessionTask.defaultPriority)
        await MainActor.run { provider.updatePriority(.visible, for: cancelReq) }
        #expect(heldTask?.priority == URLSessionTask.highPriority)
        loadTask.cancel()
        let result = await loadTask.value
        #expect(result == nil)
        try await TestImageHelpers.waitUntil {
            StubURLProtocol.state.withLock { $0.cancelledURLs.contains(cancelURL) }
        }
    }

    @Test(.timeLimit(.minutes(1))) func oversizedResponseIsCancelledWhileDownloading() async throws {
        let url = try #require(URL(string: "https://example.test/huge-\(UUID().uuidString).png"))
        StubURLProtocol.state.withLock { st in
            st.unfinishedURLs.insert(url)
            st.responses[url] = .init(
                statusCode: 200, data: Data(count: 4096), headers: ["Content-Length": "1000000000"])
        }
        let (provider, session) = makeStubProvider(maxDataBytes: 1024)
        defer { session.invalidateAndCancel() }
        let request = DisplayImageRequest(
            key: DisplayImageKey(url), targetPixelSize: CGSize(width: 64, height: 64), scale: 1)
        // The response never finishes, so returning at all means the download was cancelled.
        #expect(await provider.loadImage(for: request, priority: .visible) == nil)
    }

    nonisolated private static let scale = max(
        1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)

    /// Errors that may pass are tried again, twice at most, and all others end the load at once.
    @Test(arguments: 0..<UInt64(40 * scale))
    func randomFailuresAreTriedAgainIfTheyMayPass(seed: UInt64) async throws {
        var rng = TestRNG(seed: 0x4E7_FA11 ^ seed)
        let passing: [StubURLProtocol.Failure] = [
            .status(500), .status(503), .status(429), .status(408), .error(.timedOut), .error(.networkConnectionLost),
            .error(.notConnectedToInternet), .error(.cannotConnectToHost),
        ]
        let lasting: [StubURLProtocol.Failure] = [
            .status(404), .status(403), .status(410), .error(.badServerResponse), .error(.serverCertificateUntrusted),
        ]
        let failures = (0..<rng.int(in: 0..<5)).map { _ in (mayPass: rng.chance(75), pick: rng.next()) }
        let url = try #require(URL(string: "https://example.test/flaky-\(UUID().uuidString).png"))
        let png = try makePNGData(width: 20, height: 20, r: 1, g: 0, b: 0)
        StubURLProtocol.state.withLock { st in
            st.responses[url] = .init(statusCode: 200, data: png, headers: [:])
            st.failures[url] = failures.map { failure in
                let kinds = failure.mayPass ? passing : lasting
                return kinds[Int(failure.pick % UInt64(kinds.count))]
            }
        }
        let (provider, session) = makeStubProvider()
        defer { session.invalidateAndCancel() }
        let request = DisplayImageRequest(
            key: DisplayImageKey(url), targetPixelSize: CGSize(width: 20, height: 20), scale: 1)

        let passed = failures.prefix { $0.mayPass }.count
        let image = await provider.loadImage(for: request, priority: .visible)
        #expect((image != nil) == (failures.count == passed && passed < 3))
        #expect(StubURLProtocol.state.withLock { $0.requestCounts[url] } == min(passed + 1, 3))
    }

    /// Requests for one file at any sizes share its download, which ends early only if none wants it any more.
    @Test(arguments: 0..<UInt64(20 * scale))
    func oneDownloadServesAllThatWantIt(seed: UInt64) async throws {
        var rng = TestRNG(seed: 0x0DD_10AD ^ seed)
        let url = try #require(URL(string: "https://example.test/shared-\(UUID().uuidString).png"))
        let png = try makePNGData(width: 400, height: 400, r: 0, g: 1, b: 0)
        StubURLProtocol.state.withLock { st in
            st.holdURLs.insert(url)
            st.responses[url] = .init(statusCode: 200, data: png, headers: [:])
        }
        let (provider, session) = makeStubProvider()
        defer { session.invalidateAndCancel() }
        let cancelsAll = rng.chance(30)
        let loads = (0..<rng.int(in: 1..<6)).map { _ in
            let side = CGFloat(rng.pick([40, 40, 100, 200, 390]))
            let request = DisplayImageRequest(
                key: DisplayImageKey(url), targetPixelSize: CGSize(width: side, height: side), scale: 1)
            let priority = rng.pick([DisplayImagePriority.prefetch, .nearby, .visible])
            let task = Task { await provider.loadImage(for: request, priority: priority) }
            return (request: request, priority: priority, isCancelled: cancelsAll || rng.chance(40), task: task)
        }
        try await TestImageHelpers.waitUntil(timeout: .seconds(10)) {
            provider.waitingCount == loads.count
                && StubURLProtocol.state.withLock { $0.heldProtocols[url]?.isEmpty == false }
        }
        for load in loads where load.isCancelled { load.task.cancel() }
        // The download is as urgent as the most urgent request that still waits for it.
        func isAsUrgent(as wanted: [DisplayImagePriority]) -> Bool {
            let urgency: Float =
                wanted.contains(.visible)
                ? URLSessionTask.highPriority
                : wanted.contains(.nearby) ? URLSessionTask.defaultPriority : URLSessionTask.lowPriority
            return StubURLProtocol.state.withLock { $0.heldProtocols[url]?.first?.task?.priority } == urgency
        }
        let waiting = loads.filter { !$0.isCancelled }
        if let first = waiting.first {
            try await TestImageHelpers.waitUntil(timeout: .seconds(5)) { isAsUrgent(as: waiting.map(\.priority)) }
            let changed = rng.pick([DisplayImagePriority.prefetch, .nearby, .visible])
            await provider.updatePriority(changed, for: first.request)
            #expect(isAsUrgent(as: waiting.map { $0.request == first.request ? changed : $0.priority }))
        }
        if loads.allSatisfy(\.isCancelled) {
            try await TestImageHelpers.waitUntil {
                StubURLProtocol.state.withLock { $0.cancelledURLs.contains(url) }
            }
        } else {
            StubURLProtocol.releaseHeld(url: url)
        }
        for load in loads {
            let image = await load.task.value
            let width = 0.85 * load.request.targetPixelSize.width
            if !load.isCancelled { #expect(image.map { CGFloat($0.width) >= width } == true) }
        }
        #expect(StubURLProtocol.state.withLock { $0.requestCounts[url] } == 1)
        #expect(provider.waitingCount == 0)
    }

    @Test func aBrokenFileIsNotKeptOnDisk() async throws {
        let url = try #require(URL(string: "https://example.test/broken-\(UUID().uuidString).png"))
        let broken = Data("<html>Sign in to this network</html>".utf8)
        StubURLProtocol.state.withLock { $0.responses[url] = .init(statusCode: 200, data: broken, headers: [:]) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let disk = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0)
        config.urlCache = disk
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        disk.storeCachedResponse(CachedURLResponse(response: response, data: broken), for: URLRequest(url: url))
        try #require(disk.cachedResponse(for: URLRequest(url: url)) != nil)

        let request = DisplayImageRequest(
            key: DisplayImageKey(url), targetPixelSize: CGSize(width: 20, height: 20), scale: 1)
        #expect(await URLDisplayImageProvider(session: session).loadImage(for: request, priority: .visible) == nil)
        #expect(disk.cachedResponse(for: URLRequest(url: url)) == nil)
    }
}
