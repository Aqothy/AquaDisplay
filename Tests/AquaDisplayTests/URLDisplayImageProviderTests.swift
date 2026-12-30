import CoreGraphics
import Foundation
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import AquaDisplay

struct URLDisplayImageProviderTests {
    /// Answers with a picture, or with the status that the address names.
    private final class Server: URLProtocol {
        static let picture = Mutex(Data())
        static let answers = Atomic(0)

        override static func canInit(with request: URLRequest) -> Bool { true }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            Self.answers.add(1, ordering: .relaxed)
            guard let url = request.url,
                let response = HTTPURLResponse(
                    url: url, statusCode: Int(url.lastPathComponent) ?? 200, httpVersion: nil, headerFields: nil)
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: url.lastPathComponent == "broken" ? Data([1, 2]) : Self.picture.withLock { $0 })
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    @Test func aPictureIsLoadedOnceAndErrorsAreNotKept() async throws {
        let picture = try DisplayImageDecoderAndCacheTests.encode(
            TestImageHelpers.makeSolidImage(width: 200, height: 150), type: .png)
        Server.picture.withLock { $0 = picture }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Server.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let provider = URLDisplayImageProvider(session: session)
        func request(_ key: String) -> DisplayImageRequest {
            DisplayImageRequest(
                key: DisplayImageKey(key), targetPixelSize: CGSize(width: 100, height: 100), scale: 1, contentMode: .aspectFit)
        }

        let good = request("https://example.com/picture")
        #expect(await provider.cachedImage(for: good) == nil)
        let image = try #require(await provider.loadImage(for: good, priority: .visible))
        #expect(max(image.width, image.height) == 100)
        #expect(await provider.cachedImage(for: good) === image)
        for key in ["https://example.com/404", "https://example.com/500", "https://example.com/broken", "", "http://["] {
            #expect(await provider.loadImage(for: request(key), priority: .visible) == nil)
            #expect(await provider.cachedImage(for: request(key)) == nil)
        }
        #expect(Server.answers.load(ordering: .relaxed) == 4)
    }
}
