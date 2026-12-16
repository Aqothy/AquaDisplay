public import CoreGraphics
import CoreVideo
public import Foundation
import IOSurface
import ImageIO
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
            self.maxSourceDimension = max(1, maxSourceDimension)
            self.maxSourcePixelCount = max(1, maxSourcePixelCount)
            self.maxAspectFillMultiplier = max(1, maxAspectFillMultiplier)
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
        guard let source = CGImageSourceCreateWithData(data as CFData, uncachedSourceOptions) else {
            return nil
        }
        return orientedPixelSize(of: source)
    }

    /// Reads the EXIF-oriented pixel dimensions of the image file at `url` from its header without
    /// decoding pixel data.
    public static func imagePixelSize(from url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, uncachedSourceOptions) else {
            return nil
        }
        return orientedPixelSize(of: source)
    }

    /// Decodes and optionally downsamples `data` to a display-ready, EXIF-oriented `CGImage`.
    ///
    /// Never upscales beyond the source image's natural pixel dimensions. Call off the main thread.
    public static func decode(
        data: Data, maxPixelSize: Int? = nil, options: Options = Options()
    ) throws -> CGImage {
        let source = try makeSource(data: data, maxDataBytes: options.maxDataBytes)
        let sourceSize = try validatedPixelSize(of: source, options: options)
        return try decode(source: source, sourceSize: sourceSize, maxPixelSize: maxPixelSize, options: options)
    }

    /// Decodes and optionally downsamples the image file at `url` to a display-ready, EXIF-oriented
    /// `CGImage`.
    ///
    /// Never upscales beyond the source image's natural pixel dimensions. Call off the main thread.
    public static func decode(
        url: URL, maxPixelSize: Int? = nil, options: Options = Options()
    ) throws -> CGImage {
        let source = try makeSource(url: url, maxDataBytes: options.maxDataBytes)
        let sourceSize = try validatedPixelSize(of: source, options: options)
        return try decode(source: source, sourceSize: sourceSize, maxPixelSize: maxPixelSize, options: options)
    }

    /// Decodes and downsamples `data` sized accurately for `request`'s pixel size, content mode,
    /// and dynamic range.
    public static func decode(
        data: Data, for request: DisplayImageRequest, options: Options = Options()
    ) throws -> CGImage {
        let resolved = resolvedOptions(options, for: request)
        let source = try makeSource(data: data, maxDataBytes: resolved.maxDataBytes)
        return try decode(source: source, for: request, options: resolved)
    }

    /// Decodes and downsamples the image file at `url` sized accurately for `request`.
    public static func decode(
        url: URL, for request: DisplayImageRequest, options: Options = Options()
    ) throws -> CGImage {
        let resolved = resolvedOptions(options, for: request)
        let source = try makeSource(url: url, maxDataBytes: resolved.maxDataBytes)
        return try decode(source: source, for: request, options: resolved)
    }

    /// Promotes an 8-bit SDR `CGImage` into an `IOSurface`-backed `CGImage` so Core Animation
    /// composites it zero-copy without main-thread `CA::Render::copy_image` stalls.
    ///
    /// Call off the main thread before inserting images from custom decoders (such as Nuke,
    /// Kingfisher, or SDWebImage) into your memory cache so both initial display and cache-hit
    /// scroll-back stay zero-copy at 1× memory. HDR and oversized images are returned unmodified.
    public static func prepareForDisplay(_ image: CGImage) -> CGImage {
        guard !isHDRImage(image) else { return image }
        let width = image.width
        let height = image.height
        let maxW = Int(IOSurfaceGetPropertyMaximum(kIOSurfaceWidth))
        let maxH = Int(IOSurfaceGetPropertyMaximum(kIOSurfaceHeight))
        guard width >= 1, height >= 1, width <= maxW, height <= maxH else { return image }

        var pixelBuffer: CVPixelBuffer?
        guard
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                displayPixelBufferAttributes, &pixelBuffer) == kCVReturnSuccess,
            let buffer = pixelBuffer
        else { return image }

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
        if let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(),
            let plist = colorSpace.copyPropertyList()
        {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, plist)
        }

        let opaque = isOpaqueImage(image)
        if opaque {
            CVBufferSetAttachment(
                buffer, kCVImageBufferAlphaChannelIsOpaque, kCFBooleanTrue, .shouldPropagate)
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        let drew: Bool = {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            // Always draw into 32BGRA with premultiplied alpha so opaque sources whose skip byte
            // is zero (common from vImage/libjpeg-turbo) still receive alpha = 0xFF when composited
            // under rounded corners (`isOpaque == false`).
            guard
                let context = CGContext(
                    data: CVPixelBufferGetBaseAddress(buffer),
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                        | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            if !opaque { context.clear(rect) }
            context.draw(image, in: rect)
            context.flush()
            return true
        }()
        guard drew else { return image }

        var surfaceBacked: CGImage?
        guard
            VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &surfaceBacked)
                == noErr,
            let surfaceBacked
        else { return image }
        return surfaceBacked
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
        guard srcLong > 0 else { return 1 }
        let desiredLong: CGFloat
        switch contentMode {
        case .aspectFit:
            let scale = min(targetSize.width / sourceSize.width, targetSize.height / sourceSize.height)
            desiredLong = srcLong * min(1, scale)
        case .aspectFill, .fill:
            // Preserve crispness along the filling axis so wide/tall images in square slots are not
            // over-downsampled before GPU cropping, bounded against extreme aspect ratios.
            let scale = max(targetSize.width / sourceSize.width, targetSize.height / sourceSize.height)
            let cap = max(targetSize.width, targetSize.height) * maxAspectFillMultiplier
            desiredLong = min(srcLong * min(1, scale), cap)
        case .center:
            desiredLong = srcLong
        }
        return max(1, min(Int(ceil(srcLong)), Int(ceil(desiredLong))))
    }

    private static func resolvedOptions(
        _ options: Options, for request: DisplayImageRequest
    ) -> Options {
        guard options.dynamicRange == .standard, request.dynamicRange != .standard else {
            return options
        }
        var copy = options
        copy.dynamicRange = request.dynamicRange
        return copy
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
        source: CGImageSource, for request: DisplayImageRequest, options: Options
    ) throws -> CGImage {
        let pixelSize = try validatedPixelSize(of: source, options: options)
        let maxPx = targetMaxPixelSize(
            sourceSize: pixelSize, targetSize: request.targetPixelSize,
            contentMode: request.contentMode,
            maxAspectFillMultiplier: options.maxAspectFillMultiplier)
        return try decode(source: source, sourceSize: pixelSize, maxPixelSize: maxPx, options: options)
    }

    private static func decode(
        source: CGImageSource, sourceSize: CGSize, maxPixelSize: Int?, options: Options
    ) throws -> CGImage {
        let srcLong = max(1, Int(ceil(max(sourceSize.width, sourceSize.height))))
        let clampedMaxPx = maxPixelSize.map { max(1, min($0, srcLong)) } ?? srcLong
        var decodeOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: clampedMaxPx,
        ]
        if options.dynamicRange != .standard {
            decodeOptions[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR
        }
        let decoded: CGImage? = autoreleasepool {
            guard let raw = CGImageSourceCreateThumbnailAtIndex(source, 0, decodeOptions as CFDictionary)
            else { return nil }
            return prepareForDisplay(raw)
        }
        guard let decoded else { throw DisplayImageDecodingError.invalidImage }
        return decoded
    }

    private static func validatedPixelSize(
        of source: CGImageSource, options: Options
    ) throws -> CGSize {
        guard let size = orientedPixelSize(of: source) else {
            throw DisplayImageDecodingError.invalidImage
        }
        let width = Int(size.width)
        let height = Int(size.height)
        guard width <= options.maxSourceDimension,
            height <= options.maxSourceDimension,
            width <= options.maxSourcePixelCount / height
        else { throw DisplayImageDecodingError.dimensionsTooLarge }
        return size
    }

    private static func orientedPixelSize(of source: CGImageSource) -> CGSize? {
        guard
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
            width > 0, height > 0
        else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        // EXIF orientations 5..8 rotate by 90 or 270 degrees, swapping width and height.
        if (5...8).contains(orientation) {
            return CGSize(width: height, height: width)
        }
        return CGSize(width: width, height: height)
    }
}
