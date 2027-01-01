public import AquaText
public import CoreGraphics
import Foundation

/// How large an ``ImageItem`` is.
public enum DisplayImageSizing: Hashable, Sendable {
    /// As wide as the column, for an image of this width divided by its height. Nothing moves when the image arrives.
    case aspectRatio(CGFloat)
    /// As large as the image, or smaller to fit the column and `maxHeight`.
    case aspectFit(naturalSize: CGSize, maxHeight: CGFloat = .infinity)
}

/// An image in a row of its own. A layer shows it, so it takes no memory for text bands.
///
/// When its proportions aren't known yet, give it a guess, and see ``DisplayController/onImageLoad``.
public struct ImageItem: DisplayItem, AccessibleDisplayItem, Equatable {
    public let id: String
    public var groupID: String
    public var selectionGroupID: String?
    public var source: DisplayImageSource
    public var sizing: DisplayImageSizing
    public var contentMode: DisplayImageContentMode
    public var insets: DisplayEdgeInsets
    /// Shown while the image loads, or if it can't be.
    public var placeholderColor: TextColor?
    public var cornerRadius: CGFloat
    public var borderWidth: CGFloat = 0
    public var borderColor: TextColor?
    public var dynamicRange = DisplayImageDynamicRange.standard
    /// What VoiceOver says. It passes over an image without one.
    public var accessibilityLabel: String?

    public init(
        id: String, source: DisplayImageSource, sizing: DisplayImageSizing,
        contentMode: DisplayImageContentMode = .aspectFill, insets: DisplayEdgeInsets = .zero,
        placeholderColor: TextColor? = nil, cornerRadius: CGFloat = 0, accessibilityLabel: String? = nil
    ) {
        self.id = id
        groupID = id
        self.source = source
        self.sizing = sizing
        self.contentMode = contentMode
        self.insets = insets
        self.placeholderColor = placeholderColor
        self.cornerRadius = cornerRadius
        self.accessibilityLabel = accessibilityLabel
    }

    public func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        guard let label = accessibilityLabel, !label.isEmpty else { return nil }
        return DisplayAccessibilityDescriptor(label: label, role: .image)
    }

    public func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: ceil(insets.top + imageSize(in: constraint.width).height + insets.bottom))
    }

    public func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        let frame = CGRect(
            origin: CGPoint(x: insets.leading, y: insets.top), size: imageSize(in: constraint.width))
        return Prepared(
            size: estimatedSize(for: constraint, context: context),
            slot: DisplayImageSlot(
                id: "image", frame: frame, source: source, contentMode: contentMode, placeholderColor: placeholderColor,
                cornerRadius: cornerRadius, borderWidth: borderWidth, borderColor: borderColor, dynamicRange: dynamicRange))
    }

    private func imageSize(in columnWidth: CGFloat) -> CGSize {
        let width = max(1, columnWidth - insets.leading - insets.trailing)
        switch sizing {
        case .aspectRatio(let ratio):
            // A server that doesn't know the size of an image may say zero.
            return CGSize(width: width, height: ratio > 0 ? (width / ratio).rounded(.up) : width)
        case .aspectFit(let natural, let maxHeight):
            let (naturalWidth, naturalHeight) = (max(1, natural.width), max(1, natural.height))
            let scale = min(1, width / naturalWidth, maxHeight / naturalHeight)
            return CGSize(width: (naturalWidth * scale).rounded(.up), height: (naturalHeight * scale).rounded(.up))
        }
    }

    struct Prepared: ImagePreparedItem {
        let size: CGSize
        let slot: DisplayImageSlot

        func paintedBounds(in itemSize: CGSize) -> CGRect { .zero }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
        func imageSlots() -> [DisplayImageSlot] { [slot] }
    }
}
