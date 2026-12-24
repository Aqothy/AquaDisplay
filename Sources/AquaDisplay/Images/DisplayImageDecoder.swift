public import CoreGraphics
import CoreVideo
public import Foundation
import IOSurface
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Errors thrown by ``DisplayImageDecoder`` when input bytes cannot be safely decoded.
public enum DisplayImageDecodingError: Error, Equatable, Sendable {
    /// Input data exceeded ``DisplayImageDecoder/Options/maxDataBytes``.
    case dataTooLarge
    /// Input could not be parsed as a supported image format or lacked valid pixel dimensions.
    case invalidImage
    /// Source dimensions or total pixel count exceeded configured safety limits.
    case dimensionsTooLarge
}

/// Hardware-accelerated, zero-dependency `ImageIO` decoder and downsampler for off-main use.
///
/// Decodes JPEG, PNG, HEIC, WebP, AVIF, TIFF, BMP, RAW, and first-frame GIF/APNG directly to
/// display-ready pixel dimensions without inflating full multi-megapixel bitmaps into memory.
/// Automatically applies EXIF orientation transforms, enforces decompression-bomb limits, and
/// backs 8-bit SDR outputs with `IOSurface` memory so Core Animation composites them zero-copy
/// without main-thread `CA::Render::copy_image` commit stalls.
public enum DisplayImageDecoder {
    /// Safety limits and dynamic range configuration for decoding.
    public struct Options: Equatable, Sendable {
        public static let defaultMaxSourceDimension = 32_768
        public static let defaultMaxSourcePixelCount = 100_000_000
        public static let defaultMaxAspectFillMultiplier: CGFloat = 4

        /// Optional maximum encoded input size in bytes (`nil` disables the byte check).
        public var maxDataBytes: Int?
        /// Maximum allowed source width or height in pixels before rejecting the image.
        public var maxSourceDimension: Int
        /// Maximum allowed total source pixel count (`width * height`) before rejecting the image.
        public var maxSourcePixelCount: Int
        /// Maximum ratio by which an `.aspectFill` target may expand the long edge beyond the
        /// slot's largest pixel dimension (prevents extreme panoramic aspect ratios from allocating
        /// oversized textures).
        public var maxAspectFillMultiplier: CGFloat
        /// Preferred dynamic range for decoding (enables HDR gain-map expansion when non-standard).
        public var dynamicRange: DisplayImageDynamicRange

        public init(
            maxDataBytes: Int? = nil,
            maxSourceDimension: Int = defaultMaxSourceDimension,
            maxSourcePixelCount: Int = defaultMaxSourcePixelCount,
            maxAspectFillMultiplier: CGFloat = defaultMaxAspectFillMultiplier,
            dynamicRange: DisplayImageDynamicRange = .standard
        ) {
            self.maxDataBytes = maxDataBytes
            self.maxSourceDimension = maxSourceDimension
            self.maxSourcePixelCount = maxSourcePixelCount
            self.maxAspectFillMultiplier = maxAspectFillMultiplier
            self.dynamicRange = dynamicRange
        }
    }

    private static var uncachedSourceOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }

    private static let wideColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3) ?? DisplayRasterizer.defaultColorSpace

    private static var displayPixelBufferAttributes: CFDictionary {
        [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ] as CFDictionary
    }

    /// Reads the EXIF-oriented pixel dimensions of `data` from its container header without decoding
    /// pixel data.
    public static func imagePixelSize(from data: Data) -> CGSize? {
        (try? makeSource(data: data, maxDataBytes: nil)).flatMap(header)?.size
    }

    /// Reads the EXIF-oriented pixel dimensions of the image file at `url` from its header without
    /// decoding pixel data.
    public static func imagePixelSize(from url: URL) -> CGSize? {
        (try? makeSource(url: url, maxDataBytes: nil)).flatMap(header)?.size
    }

    /// Decodes and optionally downsamples `data` to a display-ready, EXIF-oriented `CGImage`.
    ///
    /// Never upscales beyond the source image's natural pixel dimensions. Call off the main thread.
    public static func decode(
        data: Data, maxPixelSize: Int? = nil, options: Options = Options()
    ) throws -> CGImage {
        try decode(makeSource(data: data, maxDataBytes: options.maxDataBytes), options: options) { _ in maxPixelSize }
    }

    /// Decodes and optionally downsamples the image file at `url` to a display-ready, EXIF-oriented
    /// `CGImage`.
    ///
    /// Never upscales beyond the source image's natural pixel dimensions. Call off the main thread.
    public static func decode(
        url: URL, maxPixelSize: Int? = nil, options: Options = Options()
    ) throws -> CGImage {
        try decode(makeSource(url: url, maxDataBytes: options.maxDataBytes), options: options) { _ in maxPixelSize }
    }

    /// Decodes and downsamples `data` sized accurately for `request`'s pixel size, content mode,
    /// and dynamic range.
    public static func decode(
        data: Data, for request: DisplayImageRequest, options: Options = Options()
    ) throws -> CGImage {
        try decode(makeSource(data: data, maxDataBytes: options.maxDataBytes), for: request, options: options)
    }

    /// Decodes and downsamples the image file at `url` sized accurately for `request`.
    public static func decode(
        url: URL, for request: DisplayImageRequest, options: Options = Options()
    ) throws -> CGImage {
        try decode(makeSource(url: url, maxDataBytes: options.maxDataBytes), for: request, options: options)
    }

    /// Promotes an 8-bit SDR `CGImage` into an `IOSurface`-backed `CGImage` so Core Animation
    /// composites it zero-copy without main-thread `CA::Render::copy_image` stalls.
    ///
    /// Call off the main thread before inserting images from custom decoders (such as Nuke,
    /// Kingfisher, or SDWebImage) into your memory cache so both initial display and cache-hit
    /// scroll-back stay zero-copy at 1× memory. HDR and oversized images are returned unmodified.
    public static func prepareForDisplay(_ image: CGImage) -> CGImage {
        drawnForDisplay(image, width: image.width, height: image.height) ?? image
    }

    /// `image` scaled to `width` x `height` pixels in an `IOSurface`, or `nil` if it can't be shown from one.
    private static func drawnForDisplay(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        var buffer: CVPixelBuffer?
        guard !isHDRImage(image), width <= IOSurfaceGetPropertyMaximum(kIOSurfaceWidth),
            height <= IOSurfaceGetPropertyMaximum(kIOSurfaceHeight),
            CVPixelBufferCreate(
                nil, width, height, kCVPixelFormatType_32BGRA, displayPixelBufferAttributes, &buffer)
                == kCVReturnSuccess,
            let buffer
        else { return nil }

        // Deeper SDR sources land in gamma-encoded Display P3 so 8-bit storage neither clips their
        // gamut nor bands linear-light data.
        let colorSpace: CGColorSpace =
            if image.bitsPerComponent > 8 {
                wideColorSpace
            } else if let space = image.colorSpace, space.model == .rgb {
                space
            } else {
                DisplayRasterizer.defaultColorSpace
            }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        if isOpaqueImage(image) {
            CVBufferSetAttachment(
                buffer, kCVImageBufferAlphaChannelIsOpaque, kCFBooleanTrue, .shouldPropagate)
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        // Always draw into 32BGRA with premultiplied alpha so opaque sources whose skip byte
        // is zero (common from vImage/libjpeg-turbo) still receive alpha = 0xFF when composited
        // under rounded corners (`isOpaque == false`).
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.interpolationQuality = .high
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context?.flush()
        CVPixelBufferUnlockBaseAddress(buffer, [])

        var drawn: CGImage?
        guard context != nil, VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &drawn) == noErr
        else { return nil }
        return drawn
    }

    static func isOpaqueImage(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: true
        default: false
        }
    }

    static func isHDRImage(_ image: CGImage) -> Bool {
        if image.contentHeadroom > 1 { return true }
        guard let space = image.colorSpace else { return false }
        return CGColorSpaceUsesExtendedRange(space) || CGColorSpaceUsesITUR_2100TF(space)
    }

    static func targetMaxPixelSize(
        sourceSize: CGSize, targetSize: CGSize, contentMode: DisplayImageContentMode,
        maxAspectFillMultiplier: CGFloat
    ) -> Int {
        let srcLong = max(sourceSize.width, sourceSize.height)
        let (scaleX, scaleY) = (targetSize.width / sourceSize.width, targetSize.height / sourceSize.height)
        let desiredLong: CGFloat
        switch contentMode {
        case .aspectFit:
            desiredLong = srcLong * min(1, scaleX, scaleY)
        case .aspectFill, .fill:
            // Preserve crispness along the filling axis so wide/tall images in square slots are not
            // over-downsampled before GPU cropping, bounded against extreme aspect ratios.
            let cap = max(targetSize.width, targetSize.height) * maxAspectFillMultiplier
            desiredLong = min(srcLong * min(1, max(scaleX, scaleY)), cap)
        case .center:
            desiredLong = srcLong
        }
        return max(1, Int(ceil(desiredLong)))
    }

    private static func makeSource(data: Data, maxDataBytes: Int?) throws -> CGImageSource {
        if let limit = maxDataBytes, data.count > limit {
            throw DisplayImageDecodingError.dataTooLarge
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, uncachedSourceOptions) else {
            throw DisplayImageDecodingError.invalidImage
        }
        return source
    }

    private static func makeSource(url: URL, maxDataBytes: Int?) throws -> CGImageSource {
        var resolvedURL = url
        if let limit = maxDataBytes {
            // Resolve symlinks and reject non-file URLs (such as `data:`) so neither can bypass `maxDataBytes`.
            guard url.isFileURL else { throw DisplayImageDecodingError.invalidImage }
            resolvedURL = url.resolvingSymlinksInPath()
            guard let size = try? resolvedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                throw DisplayImageDecodingError.invalidImage
            }
            if size > limit { throw DisplayImageDecodingError.dataTooLarge }
        }
        guard let source = CGImageSourceCreateWithURL(resolvedURL as CFURL, uncachedSourceOptions) else {
            throw DisplayImageDecodingError.invalidImage
        }
        return source
    }

    private static func decode(
        _ source: CGImageSource, for request: DisplayImageRequest, options: Options
    ) throws -> CGImage {
        var options = options
        if options.dynamicRange == .standard { options.dynamicRange = request.dynamicRange }
        return try decode(source, options: options) { sourceSize in
            targetMaxPixelSize(
                sourceSize: sourceSize, targetSize: request.targetPixelSize, contentMode: request.contentMode,
                maxAspectFillMultiplier: options.maxAspectFillMultiplier)
        }
    }

    private static func decode(
        _ source: CGImageSource, options: Options, maxPixelSize: (CGSize) -> Int?
    ) throws -> CGImage {
        guard let (size, isUpright) = header(of: source) else { throw DisplayImageDecodingError.invalidImage }
        let sourceLong = Int(max(size.width, size.height))
        guard sourceLong <= options.maxSourceDimension,
            size.width * size.height <= CGFloat(options.maxSourcePixelCount)
        else { throw DisplayImageDecodingError.dimensionsTooLarge }
        let long = max(1, min(maxPixelSize(size) ?? sourceLong, sourceLong))
        let isHDR = options.dynamicRange != .standard
        let isPlainJPEG = !isHDR && isUpright && CGImageSourceGetType(source) as String? == UTType.jpeg.identifier
        let decoded = autoreleasepool {
            (isPlainJPEG ? decodeJPEG(source, size: size, long: long) : nil)
                ?? decodeThumbnail(source, long: long, isHDR: isHDR)
        }
        guard let decoded else { throw DisplayImageDecodingError.invalidImage }
        return decoded
    }

    private static func decodeThumbnail(_ source: CGImageSource, long: Int, isHDR: Bool) -> CGImage? {
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: long,
        ]
        if isHDR { options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(prepareForDisplay)
    }

    /// What ``decodeThumbnail(_:long:isHDR:)`` gives, up to a third sooner: decoded and scaled straight into the
    /// surface. Other formats gain nothing from it, and gray images are scaled in another color space.
    private static func decodeJPEG(_ source: CGImageSource, size: CGSize, long: Int) -> CGImage? {
        let sourceLong = max(size.width, size.height)
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceSubsampleFactor: [8, 4, 2].first { Int(sourceLong) / $0 >= long } ?? 1,
        ]
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary),
            image.colorSpace?.model == .rgb
        else { return nil }
        let scale = CGFloat(long) / sourceLong
        return drawnForDisplay(
            image, width: max(1, Int((size.width * scale).rounded())),
            height: max(1, Int((size.height * scale).rounded())))
    }

    /// The size of the image once turned upright, and whether it is stored that way.
    private static func header(of source: CGImageSource) -> (size: CGSize, isUpright: Bool)? {
        guard
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
            let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
            width > 0, height > 0
        else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        // EXIF orientations 5..8 rotate by 90 or 270 degrees, swapping width and height.
        let isTurned = (5...8).contains(orientation)
        return (
            isTurned ? CGSize(width: height, height: width) : CGSize(width: width, height: height), orientation == 1
        )
    }
}
