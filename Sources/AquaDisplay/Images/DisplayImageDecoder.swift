public import CoreGraphics
import CoreVideo
public import Foundation
import IOSurface
import ImageIO
import VideoToolbox

public enum DisplayImageDecodingError: Error, Equatable, Sendable {
    /// There are more than ``DisplayImageDecoder/Options/maxDataBytes``.
    case dataTooLarge
    /// ImageIO can't read it.
    case invalidImage
    /// A small file can hold an image that would fill the memory.
    case dimensionsTooLarge
}

/// Decodes images by ImageIO at the size that a slot shows them, into a surface that Core Animation shows without a copy.
///
/// Call it off the main thread.
public enum DisplayImageDecoder {
    public struct Options: Equatable, Sendable {
        public var maxDataBytes: Int?

        public init(maxDataBytes: Int? = nil) { self.maxDataBytes = maxDataBytes }
    }

    static let maxPixelCount: CGFloat = 100_000_000

    /// The image in `data`, upright, and as large as `request` needs it but no larger than it is.
    public static func decode(
        data: Data, for request: DisplayImageRequest, options: Options = Options()
    ) throws -> CGImage {
        if let limit = options.maxDataBytes, data.count > limit { throw DisplayImageDecodingError.dataTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
            let size = uprightSize(of: source)
        else { throw DisplayImageDecodingError.invalidImage }
        guard size.width * size.height <= maxPixelCount else { throw DisplayImageDecodingError.dimensionsTooLarge }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide(of: size, for: request),
        ]
        if request.dynamicRange != .standard { options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR }
        let image = autoreleasepool {
            CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(prepareForDisplay)
        }
        guard let image else { throw DisplayImageDecodingError.invalidImage }
        return image
    }

    /// Copies `image` into a surface, which Core Animation shows without copying it on the main thread. Returns it as it
    /// is if it is in HDR or larger than a surface can be.
    ///
    /// Call it for images from other decoders, such as Nuke, Kingfisher, or SDWebImage, before you cache them.
    public static func prepareForDisplay(_ image: CGImage) -> CGImage {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var buffer: CVPixelBuffer?
        guard !isHDRImage(image), image.width <= IOSurfaceGetPropertyMaximum(kIOSurfaceWidth),
            image.height <= IOSurfaceGetPropertyMaximum(kIOSurfaceHeight),
            CVPixelBufferCreate(
                nil, image.width, image.height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
                == kCVReturnSuccess,
            let buffer
        else { return image }
        // Eight bits hold the colors of deeper images best in Display P3, which is wide and stored by brightness.
        let space =
            image.bitsPerComponent > 8 ? DisplayRasterizer.colorSpace(isWideGamut: true)
            : image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? DisplayRasterizer.defaultColorSpace
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        if isOpaqueImage(image) {
            CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelIsOpaque, kCFBooleanTrue, .shouldPropagate)
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        // With alpha also for opaque images, as some have zeros in the byte that isn't used.
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context?.flush()
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var copy: CGImage?
        guard context != nil, VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &copy) == noErr
        else { return image }
        return copy ?? image
    }

    static func isOpaqueImage(_ image: CGImage) -> Bool {
        [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    }

    private static func isHDRImage(_ image: CGImage) -> Bool {
        image.contentHeadroom > 1
            || image.colorSpace.map { CGColorSpaceUsesExtendedRange($0) || CGColorSpaceUsesITUR_2100TF($0) } ?? false
    }

    static func uprightSize(of source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
            let height = properties[kCGImagePropertyPixelHeight] as? CGFloat, width > 0, height > 0
        else { return nil }
        // Orientations from 5 on are turned by a quarter.
        let isTurned = (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        return isTurned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// How many pixels the longer side of an image of `size` needs to fill or fit the slot.
    static func longSide(of size: CGSize, for request: DisplayImageRequest) -> Int {
        let scales = (request.targetPixelSize.width / size.width, request.targetPixelSize.height / size.height)
        let scale = request.contentMode == .aspectFill ? max(scales.0, scales.1) : min(scales.0, scales.1)
        return max(1, Int((max(size.width, size.height) * min(1, scale)).rounded()))
    }
}
