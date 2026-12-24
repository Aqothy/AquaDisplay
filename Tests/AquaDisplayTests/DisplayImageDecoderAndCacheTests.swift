import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import AquaDisplay

struct DisplayImageDecoderAndCacheTests {
    private static func encode(
        _ image: CGImage, type: UTType, orientation: Int? = nil, isProgressive: Bool = false
    ) throws -> Data {
        let data = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        if let orientation { props[kCGImagePropertyOrientation] = orientation }
        if isProgressive { props[kCGImagePropertyJFIFDictionary] = [kCGImagePropertyJFIFIsProgressive: true] }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private static func samplePixel(
        _ image: CGImage, x: Int, yFromTop: Int
    ) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let w = image.width
        let h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let idx = (yFromTop * w + x) * 4
        return (buf[idx], buf[idx + 1], buf[idx + 2], buf[idx + 3])
    }

    @Test func headerInspectionAndExifTransformRespectOrientation() throws {
        let raw = try TestImageHelpers.makeQuadrantImage(width: 240, height: 120)
        // EXIF 6 = 90 degrees clockwise: 240x120 becomes 120x240, original Top-Left (Red) moves to Top-Right.
        let rotatedJPEG = try Self.encode(raw, type: .jpeg, orientation: 6)

        #expect(DisplayImageDecoder.imagePixelSize(from: rotatedJPEG) == CGSize(width: 120, height: 240))

        let decoded = try DisplayImageDecoder.decode(data: rotatedJPEG, maxPixelSize: 120)
        #expect(decoded.width == 60)
        #expect(decoded.height == 120)
        let topRight = try Self.samplePixel(decoded, x: 50, yFromTop: 10)
        #expect(topRight.r > 200 && topRight.g < 60 && topRight.b < 60)
    }

    @Test func decoderNeverUpscalesAndPreservesAlphaAndURLDecode() throws {
        let small = try TestImageHelpers.makeQuadrantImage(width: 64, height: 48, hasAlpha: true)
        let png = try Self.encode(small, type: .png)

        let decoded = try DisplayImageDecoder.decode(data: png, maxPixelSize: 512)
        #expect(decoded.width == 64)
        #expect(decoded.height == 48)
        let bottomRight = try Self.samplePixel(decoded, x: 54, yFromTop: 38)
        #expect(bottomRight.a < 180)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aquadisplay-img-\(UUID().uuidString).png")
        try png.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(DisplayImageDecoder.imagePixelSize(from: tmp) == CGSize(width: 64, height: 48))
        let fromURL = try DisplayImageDecoder.decode(url: tmp, maxPixelSize: 32)
        #expect(fromURL.width == 32)
        #expect(fromURL.height == 24)
    }

    /// Every way through the decoder gives what ImageIO's own thumbnail shows, also of damaged files.
    @Test(
        arguments:
            0..<UInt64(40 * max(1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)))
    func randomImagesDecodeAsImageIOScalesThem(seed: UInt64) throws {
        var rng = TestRNG(seed: 0xDEC0_DE00 ^ seed)
        let (width, height) = (rng.int(in: 1..<260), rng.int(in: 1..<260))
        let type = rng.pick([UTType.jpeg, .jpeg, .jpeg, .png, .heic])
        let name = rng.pick([CGColorSpace.sRGB, CGColorSpace.displayP3, CGColorSpace.genericGrayGamma2_2])
        let isCMYK = type == .jpeg && rng.chance(20)
        let space = isCMYK ? CGColorSpaceCreateDeviceCMYK() : try #require(CGColorSpace(name: name))
        let alpha: CGImageAlphaInfo =
            space.model != .rgb ? .none : type == .png ? .premultipliedFirst : .noneSkipFirst
        let canvas = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: alpha.rawValue))
        for _ in 0..<20 {
            let channels = (0..<space.numberOfComponents).map { _ in CGFloat(rng.int(in: 0..<256)) / 255 }
            canvas.setFillColor(
                try #require(CGColor(colorSpace: space, components: channels + [type == .png ? 0.7 : 1])))
            canvas.fill(
                CGRect(
                    x: rng.int(in: 0..<width), y: rng.int(in: 0..<height), width: rng.int(in: 1..<200),
                    height: rng.int(in: 1..<200)))
        }
        var data = try Self.encode(
            try #require(canvas.makeImage()), type: type, orientation: rng.pick([1, 1, 1, rng.int(in: 1..<9)]),
            isProgressive: rng.chance(30))
        // As an interrupted download or a bad disk leaves it, behind the header.
        if type == .jpeg, rng.chance(15) { data = data.prefix(rng.int(in: data.count / 2..<data.count)) }
        if type == .jpeg, rng.chance(15) { data[rng.int(in: data.count / 2..<data.count)] ^= 0x55 }
        guard let size = DisplayImageDecoder.imagePixelSize(from: data) else {
            #expect(throws: DisplayImageDecodingError.invalidImage) { try DisplayImageDecoder.decode(data: data) }
            return
        }
        let long = rng.int(in: 1..<Int(max(size.width, size.height)) + 1)

        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: long,
        ]
        // ImageIO doesn't scale HEIC down to a few pixels.
        guard let expected = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return }
        let decoded = try DisplayImageDecoder.decode(data: data, maxPixelSize: long)
        #expect(abs(decoded.width - expected.width) <= 1 && abs(decoded.height - expected.height) <= 1)
        // ImageIO itself is sometimes a pixel short.
        #expect((long - 1...long).contains(max(decoded.width, decoded.height)))
        guard decoded.width == expected.width, decoded.height == expected.height else { return }
        func pixels(_ image: CGImage) throws -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let context = try #require(
                CGContext(
                    data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4,
                    space: DisplayRasterizer.defaultColorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            )
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return bytes
        }
        let furthest = zip(try pixels(decoded), try pixels(expected)).map { abs(Int($0) - Int($1)) }.max()
        #expect(furthest ?? 0 <= 4)
    }

    @Test func aspectFillDownsamplingAvoidsBlurryPanoramicOverDownsampling() throws {
        let wide = try TestImageHelpers.makeQuadrantImage(width: 1600, height: 400)
        let jpeg = try Self.encode(wide, type: .jpeg)

        let fillReq = DisplayImageRequest(
            key: "wide", targetPixelSize: CGSize(width: 200, height: 200), scale: 2,
            contentMode: .aspectFill)
        let fillImg = try DisplayImageDecoder.decode(data: jpeg, for: fillReq)
        #expect(fillImg.height == 200)
        #expect(fillImg.width == 800)

        let fitReq = DisplayImageRequest(
            key: "wide", targetPixelSize: CGSize(width: 200, height: 200), scale: 2,
            contentMode: .aspectFit)
        let fitImg = try DisplayImageDecoder.decode(data: jpeg, for: fitReq)
        #expect(fitImg.width == 200)
        #expect(fitImg.height == 50)

        let capped = DisplayImageDecoder.targetMaxPixelSize(
            sourceSize: CGSize(width: 10_000, height: 100),
            targetSize: CGSize(width: 200, height: 200),
            contentMode: .aspectFill,
            maxAspectFillMultiplier: 4)
        #expect(capped == 800)
    }

    @Test func decoderEnforcesSafetyLimitsIncludingSymlinksDataURLsAndHDR() throws {
        let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let img = try TestImageHelpers.makeQuadrantImage(width: 300, height: 200)
        let jpeg = try Self.encode(img, type: .jpeg)

        #expect(throws: DisplayImageDecodingError.invalidImage) {
            _ = try DisplayImageDecoder.decode(data: Data())
        }
        #expect(throws: DisplayImageDecodingError.invalidImage) {
            _ = try DisplayImageDecoder.decode(data: Data("not an image".utf8))
        }
        #expect(throws: DisplayImageDecodingError.dataTooLarge) {
            _ = try DisplayImageDecoder.decode(
                data: jpeg, options: DisplayImageDecoder.Options(maxDataBytes: 16))
        }
        #expect(throws: DisplayImageDecodingError.dimensionsTooLarge) {
            _ = try DisplayImageDecoder.decode(
                data: jpeg, options: DisplayImageDecoder.Options(maxSourceDimension: 100))
        }
        #expect(throws: DisplayImageDecodingError.dimensionsTooLarge) {
            _ = try DisplayImageDecoder.decode(
                data: jpeg, options: DisplayImageDecoder.Options(maxSourcePixelCount: 10_000))
        }

        // Symlinks and `data:` URLs must not bypass `maxDataBytes`.
        let dir = FileManager.default.temporaryDirectory
        let targetURL = dir.appendingPathComponent("aquadisplay-target-\(UUID().uuidString).jpg")
        let linkURL = dir.appendingPathComponent("aquadisplay-link-\(UUID().uuidString).jpg")
        try jpeg.write(to: targetURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)
        defer {
            try? FileManager.default.removeItem(at: linkURL)
            try? FileManager.default.removeItem(at: targetURL)
        }
        #expect(throws: DisplayImageDecodingError.dataTooLarge) {
            _ = try DisplayImageDecoder.decode(
                url: linkURL, options: DisplayImageDecoder.Options(maxDataBytes: 16))
        }
        let dataURL = try #require(URL(string: "data:image/jpeg;base64,\(jpeg.base64EncodedString())"))
        #expect(throws: DisplayImageDecodingError.invalidImage) {
            _ = try DisplayImageDecoder.decode(
                url: dataURL, options: DisplayImageDecoder.Options(maxDataBytes: 16))
        }

        // 8-bit SDR JPEG decoded with `.constrainedHigh` stays opaque & display-ready.
        let hdrDecoded = try DisplayImageDecoder.decode(
            data: jpeg, maxPixelSize: 150,
            options: DisplayImageDecoder.Options(dynamicRange: .constrainedHigh))
        #expect(hdrDecoded.width == 150)
        #expect(hdrDecoded.height == 100)
        #expect(DisplayImageDecoder.isOpaqueImage(hdrDecoded))

        // 16-bit SDR sources still get the 8-bit `IOSurface`-backed promotion.
        let deep = try #require(
            CGContext(
                data: nil, width: 64, height: 48, bitsPerComponent: 16, bytesPerRow: 0, space: cs,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        deep.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        deep.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let deepDecoded = try DisplayImageDecoder.decode(data: Self.encode(try #require(deep.makeImage()), type: .png))
        #expect(deepDecoded.bitsPerComponent == 8)
    }

    @Test func prepareForDisplayFixesZeroSkipByteOpacityAndRequestClampsExtremes() throws {
        // Construct a raw BGRX (`noneSkipFirst`) red image whose unused skip byte is `0x00`.
        let size = 16
        var rawBytes = [UInt8](repeating: 0, count: size * size * 4)
        for pixel in 0..<(size * size) {
            rawBytes[pixel * 4 + 0] = 0  // B
            rawBytes[pixel * 4 + 1] = 0  // G
            rawBytes[pixel * 4 + 2] = 255  // R
            rawBytes[pixel * 4 + 3] = 0  // unused X = 0
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let provider = try #require(CGDataProvider(data: Data(rawBytes) as CFData))
        let bgrx = try #require(
            CGImage(
                width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: size * 4, space: cs,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                        | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))

        let prepared = DisplayImageDecoder.prepareForDisplay(bgrx)
        #expect(DisplayImageDecoder.isOpaqueImage(prepared))
        // Composite over green with rounded corners (`isOpaque == false`): must remain pure red.
        let container = CALayer()
        container.frame = CGRect(x: 0, y: 0, width: size, height: size)
        container.backgroundColor = CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
        let imgLayer = CALayer()
        imgLayer.frame = container.bounds
        imgLayer.cornerRadius = 4
        imgLayer.masksToBounds = true
        imgLayer.isOpaque = false
        imgLayer.contents = prepared
        container.addSublayer(imgLayer)

        var rendered = [UInt8](repeating: 0, count: size * size * 4)
        let rctx = try #require(
            CGContext(
                data: &rendered, width: size, height: size, bitsPerComponent: 8,
                bytesPerRow: size * 4, space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        container.render(in: rctx)
        let mid = (size / 2 * size + size / 2) * 4
        #expect(rendered[mid] > 240 && rendered[mid + 1] < 10 && rendered[mid + 2] < 10)

        // Sizes and scales that make no sense become ones that do, and nearly equal scales make equal requests.
        let huge = DisplayImageRequest(
            key: "huge",
            targetPixelSize: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .nan),
            scale: 2.004)
        let same = DisplayImageRequest(
            key: "huge",
            targetPixelSize: CGSize(width: CGFloat.greatestFiniteMagnitude, height: -5),
            scale: 1.996)
        #expect(huge == same)
        #expect(huge.scale == same.scale)
        #expect(huge.hashValue == same.hashValue)
    }

    @Test func imageCacheTracksBytesEvictsLRUAndMatchesSmallPanoramicAndCenterRequests() throws {
        let imgA = try TestImageHelpers.makeQuadrantImage(width: 100, height: 100)
        let imgB = try TestImageHelpers.makeQuadrantImage(width: 100, height: 100)
        let imgC = try TestImageHelpers.makeQuadrantImage(width: 100, height: 100)
        let cost = DisplayImageCache.byteCost(of: imgA)
        let cache = DisplayImageCache(maxBytes: cost * 3)

        cache.insert(imgA, for: "a")
        cache.insert(imgB, for: "b")
        cache.insert(imgC, for: "c")
        #expect(cache.count == 3)
        #expect(cache.totalBytes == cost * 3)

        // Touch "a" and "c" so "b" becomes LRU; inserting "d" evicts "b".
        let reqA = DisplayImageRequest(key: "a", targetPixelSize: CGSize(width: 90, height: 90), scale: 2)
        #expect(cache.image(for: reqA) === imgA)
        #expect(cache.image(for: DisplayImageKey("c")) === imgC)
        let imgD = try TestImageHelpers.makeQuadrantImage(width: 100, height: 100)
        cache.insert(imgD, for: "d")
        #expect(cache.image(for: DisplayImageKey("b")) == nil)

        // Non-full-resolution entry misses larger sizes and `.center`, hits when full-resolution.
        let bigReq = DisplayImageRequest(key: "a", targetPixelSize: CGSize(width: 300, height: 300), scale: 2)
        let centerReq = DisplayImageRequest(
            key: "a", targetPixelSize: CGSize(width: 100, height: 100), scale: 2, contentMode: .center)
        #expect(cache.image(for: bigReq) == nil)
        #expect(cache.image(for: centerReq) == nil)
        cache.insert(imgA, for: "a", isFullResolution: true)
        #expect(cache.image(for: bigReq) === imgA)
        #expect(cache.image(for: centerReq) === imgA)

        // Smaller insert does not downgrade a higher-resolution cached entry.
        let tiny = try TestImageHelpers.makeQuadrantImage(width: 20, height: 20)
        cache.insert(tiny, for: "c")
        #expect(cache.image(for: DisplayImageKey("c")) === imgC)

        // Request-scoped insert auto-detects small natural images and panoramic capped images.
        let smallNatural = try TestImageHelpers.makeQuadrantImage(width: 80, height: 60)
        let smallReq = DisplayImageRequest(
            key: "small", targetPixelSize: CGSize(width: 400, height: 300), scale: 2,
            contentMode: .aspectFit)
        cache.insert(smallNatural, for: smallReq)
        #expect(cache.image(for: smallReq) === smallNatural)

        let panoCapped = try TestImageHelpers.makeQuadrantImage(width: 400, height: 40)
        let panoReq = DisplayImageRequest(
            key: "pano", targetPixelSize: CGSize(width: 100, height: 100), scale: 2,
            contentMode: .aspectFill)
        cache.insert(panoCapped, for: panoReq)
        #expect(cache.image(for: panoReq) === panoCapped)
        let largerPanoReq = DisplayImageRequest(
            key: "pano", targetPixelSize: CGSize(width: 300, height: 300), scale: 2,
            contentMode: .aspectFill)
        #expect(cache.image(for: largerPanoReq) == nil)

        // Dynamic ranges are isolated.
        let hdrReq = DisplayImageRequest(
            key: "a", targetPixelSize: CGSize(width: 80, height: 80), scale: 2, dynamicRange: .high)
        #expect(cache.image(for: hdrReq) == nil)

        cache.removeImage(for: "a")
        #expect(cache.image(for: DisplayImageKey("a")) == nil)
        cache.removeAll()
        #expect(cache.isEmpty)
        #expect(cache.totalBytes == 0)
    }

    private static let releasedBitmaps = Atomic(0)

    @Test func imageCacheFreesImagesOnRemoveAllAndDeinit() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        func trackedImage() throws -> CGImage {
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: 64 * 16, alignment: 16)
            let provider = try #require(
                CGDataProvider(dataInfo: nil, data: bytes, size: 64 * 16) { _, data, _ in
                    data.deallocate()
                    DisplayImageDecoderAndCacheTests.releasedBitmaps.add(1, ordering: .relaxed)
                })
            return try #require(
                CGImage(
                    width: 16, height: 16, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 64,
                    space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        }
        let cleared = DisplayImageCache()
        for i in 0..<3 { cleared.insert(try trackedImage(), for: DisplayImageKey("cleared-\(i)")) }
        cleared.removeAll()
        do {
            let dropped = DisplayImageCache()
            for i in 0..<3 { dropped.insert(try trackedImage(), for: DisplayImageKey("dropped-\(i)")) }
        }
        try await TestImageHelpers.waitUntil { Self.releasedBitmaps.load(ordering: .relaxed) == 6 }
    }
}
