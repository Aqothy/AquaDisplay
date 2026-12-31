public import AquaText
public import CoreGraphics
public import Foundation
import QuartzCore

/// Stable identifier for an asynchronously loaded image asset.
///
/// Consumers can key assets by URL string, CDN asset ID, attachment ID, or any composite key
/// (such as `"\(id)#thumb"`).
public struct DisplayImageKey: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String

    public var description: String { rawValue }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ url: URL) {
        self.rawValue = url.absoluteString
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }
}

/// How an image scales and positions inside a ``DisplayImageSlot``.
public enum DisplayImageContentMode: Hashable, Sendable {
    /// Scales preserving aspect ratio to fill the slot completely, clipping overflow (CSS `object-fit: cover`).
    case aspectFill
    /// Scales preserving aspect ratio so the entire image fits inside the slot (CSS `object-fit: contain`).
    case aspectFit
    var contentsGravity: CALayerContentsGravity { self == .aspectFill ? .resizeAspectFill : .resizeAspect }
}

/// Preferred dynamic range (SDR vs. HDR/EDR) for compositing and decoding an image slot.
public enum DisplayImageDynamicRange: Hashable, CaseIterable, Sendable {
    /// Standard dynamic range.
    case standard
    /// Constrained high dynamic range (recommended for mixed text and photo feeds).
    case constrainedHigh
    /// Full available extended dynamic range headroom.
    case high

    @available(iOS 26.0, macOS 26.0, *)
    var caDynamicRange: CALayer.DynamicRange {
        switch self {
        case .standard: .standard
        case .constrainedHigh: .constrainedHigh
        case .high: .high
        }
    }
}

/// How soon an image is wanted.
public enum DisplayImagePriority: Sendable {
    /// Its row isn't in view yet.
    case prefetch
    case visible
}

/// Where a ``DisplayImageSlot`` gets its pixels.
public enum DisplayImageSource: Hashable, Sendable {
    /// A pre-decoded in-memory `CGImage` composited directly on the GPU with zero async overhead.
    case image(CGImage)
    /// An asynchronously loaded image resolved through ``DisplayImageProvider``, with an optional
    /// low-resolution placeholder `CGImage` (such as a ThumbHash or LQIP) shown immediately until
    /// the full image arrives.
    case key(DisplayImageKey, placeholder: CGImage? = nil)
}

/// Describes a GPU-composited image sublayer positioned inside a ``DisplayPreparedItem``.
///
/// Return slots from ``ImagePreparedItem/imageSlots()`` to composite images directly on `CALayer`
/// sublayers without copying photo pixels into `IOSurface` text bands. Image layers sit above
/// ``DisplayPreparedItem/backgroundShape`` and below drawn bands so text, captions, or badges
/// drawn by ``DisplayPreparedItem/draw(in:clip:displayContext:)`` render cleanly on top.
public struct DisplayImageSlot: Equatable, Sendable {
    /// Stable identifier within the owning item so updates and resizes reuse the same layer
    /// without flashing.
    public let id: String
    /// Placement frame in the owning item's top-down coordinate space.
    public let frame: CGRect
    public let source: DisplayImageSource
    public let contentMode: DisplayImageContentMode
    /// Optional Light/Dark-adaptive solid background fill shown while loading or behind letterboxed
    /// or transparent pixels.
    public let placeholderColor: TextColor?
    public let cornerRadius: CGFloat
    public let borderWidth: CGFloat
    public let borderColor: TextColor?
    public let dynamicRange: DisplayImageDynamicRange
    /// Whether it is part of a line of text. Then it is above the highlight and background of that, as in Apple's text view.
    var isInText = false

    public init(
        id: String,
        frame: CGRect,
        source: DisplayImageSource,
        contentMode: DisplayImageContentMode = .aspectFill,
        placeholderColor: TextColor? = nil,
        cornerRadius: CGFloat = 0,
        borderWidth: CGFloat = 0,
        borderColor: TextColor? = nil,
        dynamicRange: DisplayImageDynamicRange = .standard
    ) {
        self.id = id
        self.frame = frame
        self.source = source
        self.contentMode = contentMode
        self.placeholderColor = placeholderColor
        self.cornerRadius = cornerRadius
        self.borderWidth = borderWidth
        self.borderColor = borderColor
        self.dynamicRange = dynamicRange
    }
}

/// What requests must share for the largest of the images decoded for them to answer all.
struct DisplayImageAsset: Hashable {
    let key: DisplayImageKey
    let contentMode: DisplayImageContentMode
    let dynamicRange: DisplayImageDynamicRange
}

/// Parameters describing the exact image asset and target pixel resolution requested by a slot.
public struct DisplayImageRequest: Hashable, Sendable {
    public let key: DisplayImageKey
    /// The slot's size times `scale`, to guide downsampling or CDN sizing.
    public let targetPixelSize: CGSize
    /// Rounded to hundredths, so that equal scales computed differently make equal requests.
    public let scale: CGFloat
    public let contentMode: DisplayImageContentMode
    public let dynamicRange: DisplayImageDynamicRange

    var asset: DisplayImageAsset { DisplayImageAsset(key: key, contentMode: contentMode, dynamicRange: dynamicRange) }

    public init(
        key: DisplayImageKey,
        targetPixelSize: CGSize,
        scale: CGFloat,
        contentMode: DisplayImageContentMode = .aspectFill,
        dynamicRange: DisplayImageDynamicRange = .standard
    ) {
        self.key = key
        self.targetPixelSize = CGSize(
            width: Self.wholePixels(targetPixelSize.width), height: Self.wholePixels(targetPixelSize.height))
        self.scale = scale.isFinite && scale > 0 ? (scale * 100).rounded() / 100 : 1
        self.contentMode = contentMode
        self.dynamicRange = dynamicRange
    }

    init(key: DisplayImageKey, slot: DisplayImageSlot, scale: CGFloat) {
        self.init(
            key: key,
            targetPixelSize: CGSize(width: slot.frame.width * scale, height: slot.frame.height * scale),
            scale: scale,
            contentMode: slot.contentMode,
            dynamicRange: slot.dynamicRange)
    }

    private static func wholePixels(_ value: CGFloat) -> CGFloat {
        value.isFinite && value > 1 ? value.rounded(.up) : 1
    }
}

/// Opt-in capability for a ``DisplayPreparedItem`` that renders one or more GPU-composited image slots.
public protocol ImagePreparedItem: DisplayPreparedItem {
    /// Returns the item's image slots. Those near the viewport are loaded and composited.
    func imageSlots() -> [DisplayImageSlot]
}

/// Loads the images of ``ImagePreparedItem`` slots, by `URLSession`, an image library, or from the app's own files.
///
/// `AquaDisplay` asks for each image once, before its row comes into view, and cancels the task when the row goes far
/// from it. ``URLDisplayImageProvider`` does this for plain URLs.
///
/// Decode with ``DisplayImageDecoder``, or pass what another decoder made through
/// ``DisplayImageDecoder/prepareForDisplay(_:)``: Core Animation would else copy its pixels on the main thread.
public protocol DisplayImageProvider: AnyObject, Sendable {
    /// Returns an image that is in memory, or `nil`. It then shows at once, without a placeholder.
    ///
    /// Keep what ``loadImage(for:priority:)`` returned, as a ``DisplayImageCache`` does: a row asks here for the image
    /// that was loaded for it ahead, and when it comes back into view.
    @MainActor func cachedImage(for request: DisplayImageRequest) -> CGImage?

    /// Loads and decodes the image for `request`, or returns `nil` if that fails. It is asked for again once its row
    /// comes back into view.
    func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage?
}
