public import AquaText
public import CoreGraphics
public import Foundation

/// How an ``ImageItem`` calculates its layout size from a ``DisplaySizeConstraint``.
public enum DisplayImageSizing: Hashable, Sendable {
    /// Fills the available constraint width (minus insets) and derives height from
    /// `width / aspectRatio` (`width / height`). Ideal for zero-CLS feeds and ``WaterfallLayout``.
    case aspectRatio(CGFloat)
    /// Uses a fixed content size in points (clamped to the constraint width and optional maxHeight).
    case fixed(CGSize)
    /// Fits `naturalSize` proportionally within the available width and optional `maxHeight`
    /// without upscaling past `naturalSize`.
    case aspectFit(naturalSize: CGSize, maxHeight: CGFloat? = nil)
}

/// A ready-to-use image item for ``DisplayController`` supporting direct `CGImage` values or
/// asynchronously loaded ``DisplayImageKey`` assets, aspect-ratio sizing, rounded corners,
/// placeholders, HDR, and VoiceOver.
///
/// `ImageItem` composites directly on GPU-backed `CALayer` sublayers and allocates zero
/// `IOSurface` raster bands.
public struct ImageItem: DisplayItem, AccessibleDisplayItem, Equatable, Sendable {
    public let id: String
    public let groupID: String
    public let selectionGroupID: String?
    public let source: DisplayImageSource
    public let sizing: DisplayImageSizing
    public let contentMode: DisplayImageContentMode
    public let contentsRect: CGRect
    public let insets: DisplayEdgeInsets
    public let placeholderColor: TextColor?
    public let failureColor: TextColor?
    public let cornerRadius: CGFloat
    public let cornerCurve: DisplayImageCornerCurve
    public let maskedCorners: DisplayImageCorners
    public let borderWidth: CGFloat
    public let borderColor: TextColor?
    public let backgroundColor: TextColor?
    public let dynamicRange: DisplayImageDynamicRange
    public let fadeDuration: TimeInterval
    public let isOpaque: Bool
    /// Explicit VoiceOver label describing the image.
    public let accessibilityLabel: String?

    public init(
        id: String,
        source: DisplayImageSource,
        sizing: DisplayImageSizing,
        contentMode: DisplayImageContentMode = .aspectFill,
        contentsRect: CGRect = DisplayImageSlot.fullContentsRect,
        insets: DisplayEdgeInsets = .zero,
        placeholderColor: TextColor? = nil,
        failureColor: TextColor? = nil,
        cornerRadius: CGFloat = 0,
        cornerCurve: DisplayImageCornerCurve = .continuous,
        maskedCorners: DisplayImageCorners = .all,
        borderWidth: CGFloat = 0,
        borderColor: TextColor? = nil,
        backgroundColor: TextColor? = nil,
        dynamicRange: DisplayImageDynamicRange = .standard,
        fadeDuration: TimeInterval = DisplayImageSlot.defaultFadeDuration,
        isOpaque: Bool = false,
        groupID: String? = nil,
        selectionGroupID: String? = nil,
        accessibilityLabel: String? = nil
    ) {
        self.id = id
        self.groupID = groupID ?? id
        self.selectionGroupID = selectionGroupID
        self.source = source
        self.sizing = sizing
        self.contentMode = contentMode
        self.contentsRect = contentsRect
        self.insets = insets
        self.placeholderColor = placeholderColor
        self.failureColor = failureColor
        self.cornerRadius = max(0, cornerRadius)
        self.cornerCurve = cornerCurve
        self.maskedCorners = maskedCorners
        self.borderWidth = max(0, borderWidth)
        self.borderColor = borderColor
        self.backgroundColor = backgroundColor
        self.dynamicRange = dynamicRange
        self.fadeDuration = max(0, fadeDuration)
        self.isOpaque = isOpaque
        self.accessibilityLabel = accessibilityLabel
    }

    /// Convenience initializer for an asynchronously loaded image sized by `aspectRatio`
    /// (`width / height`).
    public init(
        id: String,
        key: DisplayImageKey,
        aspectRatio: CGFloat,
        placeholder: CGImage? = nil,
        contentMode: DisplayImageContentMode = .aspectFill,
        insets: DisplayEdgeInsets = .zero,
        placeholderColor: TextColor? = nil,
        cornerRadius: CGFloat = 0,
        dynamicRange: DisplayImageDynamicRange = .standard,
        accessibilityLabel: String? = nil
    ) {
        self.init(
            id: id,
            source: .key(key, placeholder: placeholder),
            sizing: .aspectRatio(aspectRatio),
            contentMode: contentMode,
            insets: insets,
            placeholderColor: placeholderColor,
            cornerRadius: cornerRadius,
            dynamicRange: dynamicRange,
            accessibilityLabel: accessibilityLabel)
    }

    /// Convenience initializer for a pre-decoded `CGImage` sized by its natural aspect ratio.
    public init(
        id: String,
        image: CGImage,
        aspectRatio: CGFloat? = nil,
        contentMode: DisplayImageContentMode = .aspectFill,
        insets: DisplayEdgeInsets = .zero,
        cornerRadius: CGFloat = 0,
        dynamicRange: DisplayImageDynamicRange = .standard,
        accessibilityLabel: String? = nil
    ) {
        let ratio =
            aspectRatio
            ?? (image.height > 0 ? CGFloat(image.width) / CGFloat(image.height) : 1)
        self.init(
            id: id,
            source: .image(image),
            sizing: .aspectRatio(ratio),
            contentMode: contentMode,
            insets: insets,
            cornerRadius: cornerRadius,
            dynamicRange: dynamicRange,
            accessibilityLabel: accessibilityLabel)
    }

    public func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        guard let label = accessibilityLabel, !label.isEmpty else { return nil }
        return DisplayAccessibilityDescriptor(label: label, role: .image)
    }

    public func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext)
        -> CGSize
    {
        resolvedGeometry(for: constraint).itemSize
    }

    public func prepare(
        for constraint: DisplaySizeConstraint,
        context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        let geometry = resolvedGeometry(for: constraint)
        let slot = DisplayImageSlot(
            id: "image",
            frame: geometry.imageFrame,
            source: source,
            contentMode: contentMode,
            contentsRect: contentsRect,
            placeholderColor: placeholderColor,
            failureColor: failureColor,
            cornerRadius: cornerRadius,
            cornerCurve: cornerCurve,
            maskedCorners: maskedCorners,
            borderWidth: borderWidth,
            borderColor: borderColor,
            dynamicRange: dynamicRange,
            fadeDuration: fadeDuration,
            isOpaque: isOpaque)
        let shape = backgroundColor.map { fill in
            DisplayBackgroundShape(
                frame: CGRect(origin: .zero, size: geometry.itemSize),
                fill: fill,
                cornerRadius: cornerRadius)
        }
        return Prepared(size: geometry.itemSize, slot: slot, backgroundShape: shape)
    }

    private func resolvedGeometry(
        for constraint: DisplaySizeConstraint
    ) -> (itemSize: CGSize, imageFrame: CGRect) {
        func positive(_ value: CGFloat) -> CGFloat { value.isFinite ? max(1, value) : 1 }

        let finiteWidth = constraint.width.isFinite ? max(0, constraint.width) : 0
        let availableWidth = max(1, finiteWidth - insets.leading - insets.trailing)
        let contentSize: CGSize
        switch sizing {
        case .aspectRatio(let ratio):
            let safeRatio = ratio.isFinite && ratio > 0 ? ratio : 1
            contentSize = CGSize(
                width: availableWidth, height: max(1, (availableWidth / safeRatio).rounded(.up)))
        case .fixed(let fixed):
            contentSize = CGSize(
                width: min(availableWidth, positive(fixed.width)), height: positive(fixed.height))
        case .aspectFit(let natural, let maxHeight):
            let nw = positive(natural.width)
            let nh = positive(natural.height)
            var scale = min(1, availableWidth / nw)
            if let maxHeight, maxHeight.isFinite, maxHeight > 0 {
                scale = min(scale, maxHeight / nh)
            }
            contentSize = CGSize(
                width: max(1, (nw * scale).rounded(.up)),
                height: max(1, (nh * scale).rounded(.up)))
        }
        let rawHeight = max(1, ceil(insets.top + contentSize.height + insets.bottom))
        let itemHeight = constraint.maxHeight.map { min(rawHeight, max(1, $0)) } ?? rawHeight
        let clampedContentHeight = max(1, min(contentSize.height, itemHeight - insets.top - insets.bottom))
        let itemSize = CGSize(width: finiteWidth, height: itemHeight)
        let imageFrame = CGRect(
            x: insets.leading, y: insets.top, width: contentSize.width, height: clampedContentHeight)
        return (itemSize, imageFrame)
    }

    struct Prepared: ImagePreparedItem {
        let size: CGSize
        let slot: DisplayImageSlot
        let backgroundShape: DisplayBackgroundShape?

        func paintedBounds(in itemSize: CGSize) -> CGRect { .zero }

        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}

        func imageSlots() -> [DisplayImageSlot] { [slot] }
    }
}
