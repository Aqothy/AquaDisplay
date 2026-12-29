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
    /// Stretches independently along each axis to fill the slot (CSS `object-fit: fill`).
    case fill
    /// Centers the image at its native pixel scale without resizing.
    case center

    var contentsGravity: CALayerContentsGravity {
        switch self {
        case .aspectFill: .resizeAspectFill
        case .aspectFit: .resizeAspect
        case .fill: .resize
        case .center: .center
        }
    }
}

/// Corner curve style applied to a ``DisplayImageSlot``.
public enum DisplayImageCornerCurve: Hashable, Sendable {
    /// Apple continuous squircle curvature (matching SwiftUI `.continuous` rounded rectangles).
    case continuous
    /// Standard circular arc curvature.
    case circular

    var caCornerCurve: CALayerCornerCurve {
        switch self {
        case .continuous: .continuous
        case .circular: .circular
        }
    }
}

/// Which corners of a ``DisplayImageSlot`` are rounded when `cornerRadius > 0`.
public struct DisplayImageCorners: OptionSet, Hashable, Sendable {
    public let rawValue: UInt

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    public static let topLeft = DisplayImageCorners(rawValue: 1 << 0)
    public static let topRight = DisplayImageCorners(rawValue: 1 << 1)
    public static let bottomLeft = DisplayImageCorners(rawValue: 1 << 2)
    public static let bottomRight = DisplayImageCorners(rawValue: 1 << 3)
    public static let top: DisplayImageCorners = [.topLeft, .topRight]
    public static let bottom: DisplayImageCorners = [.bottomLeft, .bottomRight]
    public static let all: DisplayImageCorners = [.topLeft, .topRight, .bottomLeft, .bottomRight]

    // In AquaDisplay's flipped top-down layer trees (macOS `itemsLayer.isGeometryFlipped = true`
    // and UIKit on iOS), `MinY` is the visual top and `MaxY` is the visual bottom.
    var caCornerMask: CACornerMask {
        var mask: CACornerMask = []
        if contains(.topLeft) { mask.insert(.layerMinXMinYCorner) }
        if contains(.topRight) { mask.insert(.layerMaxXMinYCorner) }
        if contains(.bottomLeft) { mask.insert(.layerMinXMaxYCorner) }
        if contains(.bottomRight) { mask.insert(.layerMaxXMaxYCorner) }
        return mask
    }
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

/// Scheduling priority for an image load driven by viewport visibility.
public enum DisplayImagePriority: Int, Hashable, Comparable, Sendable {
    /// Ahead or behind in the directional preload window, not yet mounted.
    case prefetch = 0
    /// Mounted in the near-viewport buffer, ready to enter the screen.
    case nearby = 1
    /// Intersects the visible viewport right now.
    case visible = 2

    public static func < (lhs: DisplayImagePriority, rhs: DisplayImagePriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var taskPriority: TaskPriority {
        switch self {
        case .visible: .userInitiated
        case .nearby: .medium
        case .prefetch: .utility
        }
    }
}

/// Where a ``DisplayImageSlot`` gets its pixels.
public enum DisplayImageSource: Hashable, Sendable {
    /// A pre-decoded in-memory `CGImage` composited directly on the GPU with zero async overhead.
    case image(CGImage)
    /// An asynchronously loaded image resolved through ``DisplayImageProvider``, with an optional
    /// low-resolution placeholder `CGImage` (such as a ThumbHash or LQIP) shown immediately until
    /// the full image arrives.
    case key(DisplayImageKey, placeholder: CGImage? = nil)

    public static func == (lhs: DisplayImageSource, rhs: DisplayImageSource) -> Bool {
        switch (lhs, rhs) {
        case (.image(let a), .image(let b)):
            return a === b
        case (.key(let keyA, let placeholderA), .key(let keyB, let placeholderB)):
            return keyA == keyB && placeholderA === placeholderB
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .image(let image): hasher.combine(ObjectIdentifier(image))
        case .key(let key, _): hasher.combine(key)
        }
    }
}

/// Describes a GPU-composited image sublayer positioned inside a ``DisplayPreparedItem``.
///
/// Return slots from ``ImagePreparedItem/imageSlots()`` to composite images directly on `CALayer`
/// sublayers without copying photo pixels into `IOSurface` text bands. Image layers sit above
/// ``DisplayPreparedItem/backgroundShape`` and below drawn bands so text, captions, or badges
/// drawn by ``DisplayPreparedItem/draw(in:clip:displayContext:)`` render cleanly on top.
public struct DisplayImageSlot: Equatable, Sendable {
    /// Default normalized contents rectangle showing the entire image (`0...1`).
    public static let fullContentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Default cross-fade duration in seconds when an async load replaces a placeholder on screen.
    public static let defaultFadeDuration: TimeInterval = 0.15

    /// Stable identifier within the owning item so updates and resizes reuse the same layer
    /// without flashing.
    public let id: String
    /// Placement frame in the owning item's top-down coordinate space.
    public let frame: CGRect
    public let source: DisplayImageSource
    public let contentMode: DisplayImageContentMode
    /// Normalized top-down sub-rectangle of the image to display (default full image `0...1`).
    public let contentsRect: CGRect
    /// Optional Light/Dark-adaptive solid background fill shown while loading or behind letterboxed
    /// or transparent pixels.
    public let placeholderColor: TextColor?
    /// Optional fill shown if asynchronous loading returns `nil` (defaults to ``placeholderColor``).
    public let failureColor: TextColor?
    public let cornerRadius: CGFloat
    public let cornerCurve: DisplayImageCornerCurve
    public let maskedCorners: DisplayImageCorners
    public let borderWidth: CGFloat
    public let borderColor: TextColor?
    public let dynamicRange: DisplayImageDynamicRange
    /// Cross-fade duration in seconds when an asynchronous load replaces a placeholder on screen.
    ///
    /// Ignored for direct ``DisplayImageSource/image(_:)`` sources and synchronous cache hits,
    /// which display immediately with zero fade.
    public let fadeDuration: TimeInterval
    /// Hint that the loaded image has no transparent pixels and covers the entire slot.
    public let isOpaque: Bool
    /// Whether it is part of a line of text. Then it is above the highlight and background of that, as in Apple's text view.
    var isInText = false

    public init(
        id: String,
        frame: CGRect,
        source: DisplayImageSource,
        contentMode: DisplayImageContentMode = .aspectFill,
        contentsRect: CGRect = fullContentsRect,
        placeholderColor: TextColor? = nil,
        failureColor: TextColor? = nil,
        cornerRadius: CGFloat = 0,
        cornerCurve: DisplayImageCornerCurve = .continuous,
        maskedCorners: DisplayImageCorners = .all,
        borderWidth: CGFloat = 0,
        borderColor: TextColor? = nil,
        dynamicRange: DisplayImageDynamicRange = .standard,
        fadeDuration: TimeInterval = defaultFadeDuration,
        isOpaque: Bool = false
    ) {
        self.id = id
        self.frame = frame
        self.source = source
        self.contentMode = contentMode
        self.contentsRect = contentsRect
        self.placeholderColor = placeholderColor
        self.failureColor = failureColor
        self.cornerRadius = max(0, cornerRadius)
        self.cornerCurve = cornerCurve
        self.maskedCorners = maskedCorners
        self.borderWidth = max(0, borderWidth)
        self.borderColor = borderColor
        self.dynamicRange = dynamicRange
        self.fadeDuration = max(0, fadeDuration)
        self.isOpaque = isOpaque
    }
}

/// What requests must share for one decoded image to answer them.
struct DisplayImageAsset: Hashable {
    let key: DisplayImageKey
    let dynamicRange: DisplayImageDynamicRange
}

/// Parameters describing the exact image asset and target pixel resolution requested by a slot.
public struct DisplayImageRequest: Hashable, Sendable {
    public let key: DisplayImageKey
    /// Target pixel dimensions of the whole image to guide downsampling or CDN sizing: the slot's
    /// size times `scale`, and more where the slot shows only a part of the image.
    public let targetPixelSize: CGSize
    /// Rounded to hundredths, so that equal scales computed differently make equal requests.
    public let scale: CGFloat
    public let contentMode: DisplayImageContentMode
    public let dynamicRange: DisplayImageDynamicRange

    var asset: DisplayImageAsset { DisplayImageAsset(key: key, dynamicRange: dynamicRange) }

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
            targetPixelSize: CGSize(
                width: slot.frame.width / slot.contentsRect.width * scale,
                height: slot.frame.height / slot.contentsRect.height * scale),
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

/// Asynchronous image loader and optional memory-cache adapter for ``ImagePreparedItem`` slots.
///
/// Consumers own networking, authentication, CDN sizing, retries, and disk or memory caching
/// (such as Nuke, Kingfisher, SDWebImage, PINRemoteImage, `URLSession`, or local attachments),
/// or can adopt the built-in ``URLDisplayImageProvider`` for zero-dependency HTTP and disk caching.
/// `AquaDisplay` drives visibility-based scheduling, directional prefetch (as
/// ``DisplayImagePriority/prefetch`` loads that mounted slots join), request coalescing, priority
/// updates, cancellation, and offscreen memory reclamation.
///
/// For zero-copy Core Animation compositing at 1× memory (both on initial load and synchronous
/// scroll-back cache hits), decode bytes with ``DisplayImageDecoder`` or run
/// ``DisplayImageDecoder/prepareForDisplay(_:)`` in your pipeline's decode/transform stage before
/// inserting images into your memory cache.
public protocol DisplayImageProvider: AnyObject, Sendable {
    /// Synchronous fast path returning an already-decoded image from memory, or `nil` on miss.
    ///
    /// Called on the main thread during item mount so cached images render immediately with zero
    /// placeholder flash or fade-in. Keep this an O(1) memory lookup with no disk I/O or decoding.
    @MainActor func cachedImage(for request: DisplayImageRequest) -> CGImage?

    /// Asynchronously fetches and decodes the image for `request`.
    ///
    /// Respect cooperative `Task` cancellation: `AquaDisplay` cancels the task when the owning item
    /// scrolls offscreen, changes source, or the scroll host detaches.
    func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage?

    /// Progressive variant of ``loadImage(for:priority:)`` that can emit intermediate images
    /// (such as progressive JPEG scans or low-resolution previews) via `onProgress`.
    ///
    /// Intermediate images are applied only while at least one requesting slot is currently visible.
    /// The default implementation forwards to ``loadImage(for:priority:)``.
    func loadImage(
        for request: DisplayImageRequest,
        priority: DisplayImagePriority,
        onProgress: @escaping @Sendable (CGImage) -> Void
    ) async -> CGImage?

    /// Notifies the provider when an in-flight request changes priority (for example from
    /// ``DisplayImagePriority/prefetch`` to ``DisplayImagePriority/visible``).
    @MainActor func updatePriority(_ priority: DisplayImagePriority, for request: DisplayImageRequest)
}

extension DisplayImageProvider {
    @MainActor public func cachedImage(for request: DisplayImageRequest) -> CGImage? { nil }

    public func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage? {
        nil
    }

    public func loadImage(
        for request: DisplayImageRequest,
        priority: DisplayImagePriority,
        onProgress: @escaping @Sendable (CGImage) -> Void
    ) async -> CGImage? {
        await loadImage(for: request, priority: priority)
    }

    @MainActor public func updatePriority(_ priority: DisplayImagePriority, for request: DisplayImageRequest) {}
}
