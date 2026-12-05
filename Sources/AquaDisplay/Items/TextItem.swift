public import AquaText
import CoreGraphics
import Foundation

/// A ready-to-use text item for ``DisplayController`` supporting plain or styled text, padding,
/// rounded card backgrounds, selection, and VoiceOver.
///
/// `TextItem` reuses its underlying `PreparedText` across width changes without re-measuring,
/// skips redrawing unchanged top bands during streaming appends, and adapts automatically to Light
/// and Dark Mode when configured with semantic or dynamic `TextColor` values.
///
/// When ``backgroundColor`` or a visible border is set, the card fill and border are drawn with a
/// zero-bitmap ``DisplayBackgroundShape`` layer behind the rasterized text bands.
public struct TextItem: SelectableDisplayItem, AccessibleDisplayItem, Equatable, Sendable {
    public let id: String
    public let groupID: String
    public let selectionGroupID: String?
    public let content: StyledText
    public let options: TextLayoutOptions
    public let insets: DisplayEdgeInsets
    public let backgroundColor: TextColor?
    public let cornerRadius: CGFloat
    public let borderWidth: CGFloat
    public let borderColor: TextColor?
    public let isSelectable: Bool
    /// Explicit VoiceOver label, or `nil` to speak ``content``'s plain text.
    public let accessibilityLabel: String?

    public init(
        id: String,
        text: String,
        font: TextFont = .system(size: 15),
        color: TextColor = .primary,
        alignment: TextAlignment = .natural,
        options: TextLayoutOptions = TextLayoutOptions(),
        insets: DisplayEdgeInsets = .zero,
        backgroundColor: TextColor? = nil,
        cornerRadius: CGFloat = 0,
        borderWidth: CGFloat = 0,
        borderColor: TextColor? = nil,
        isSelectable: Bool = true,
        groupID: String? = nil,
        selectionGroupID: String? = nil,
        accessibilityLabel: String? = nil
    ) {
        self.init(
            id: id,
            styledText: StyledText(
                text, font: font, style: TextRunStyle(color: color), alignment: alignment),
            options: options,
            insets: insets,
            backgroundColor: backgroundColor,
            cornerRadius: cornerRadius,
            borderWidth: borderWidth,
            borderColor: borderColor,
            isSelectable: isSelectable,
            groupID: groupID,
            selectionGroupID: selectionGroupID,
            accessibilityLabel: accessibilityLabel
        )
    }

    /// Creates a text item from a pre-built `StyledText` (including one bridged from
    /// `NSAttributedString` or `AttributedString`).
    public init(
        id: String,
        styledText: StyledText,
        options: TextLayoutOptions = TextLayoutOptions(),
        insets: DisplayEdgeInsets = .zero,
        backgroundColor: TextColor? = nil,
        cornerRadius: CGFloat = 0,
        borderWidth: CGFloat = 0,
        borderColor: TextColor? = nil,
        isSelectable: Bool = true,
        groupID: String? = nil,
        selectionGroupID: String? = nil,
        accessibilityLabel: String? = nil
    ) {
        self.id = id
        self.groupID = groupID ?? id
        self.selectionGroupID = selectionGroupID
        content = styledText
        self.options = options
        self.insets = insets
        self.backgroundColor = backgroundColor
        self.cornerRadius = max(0, cornerRadius)
        self.borderWidth = max(0, borderWidth)
        self.borderColor = borderColor
        self.isSelectable = isSelectable
        self.accessibilityLabel = accessibilityLabel
    }

    public func selectableUTF16Length(context: DisplayContext) -> Int? {
        isSelectable ? content.length : nil
    }

    public func selectableText(context: DisplayContext) -> String? {
        isSelectable ? content.text : nil
    }

    public func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor?
    {
        let label = accessibilityLabel ?? content.text
        return label.isEmpty ? nil : DisplayAccessibilityDescriptor(label: label)
    }

    public func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext)
        -> CGSize
    {
        let textWidth = max(1, constraint.width - insets.leading - insets.trailing)
        let font = content.runs.first?.font ?? .system(size: 15)
        let lineHeight = options.fixedLineHeight ?? (font.lineHeight + options.lineSpacing)
        let charsPerLine = max(
            1, Int((textWidth / max(6, font.pointSize * 0.52)).rounded(.down)))
        var estimatedLines = max(1, (content.length + charsPerLine - 1) / charsPerLine)
        if options.maximumNumberOfLines > 0 {
            estimatedLines = min(estimatedLines, options.maximumNumberOfLines)
        }
        let rawHeight = max(
            1, ceil(insets.top + CGFloat(estimatedLines) * lineHeight + insets.bottom))
        let height = constraint.maxHeight.map { min(rawHeight, max(1, $0)) } ?? rawHeight
        return CGSize(width: constraint.width, height: height)
    }

    public func prepare(
        for constraint: DisplaySizeConstraint,
        context: DisplayContext,
        previous: (any DisplayPreparedItem)?
    ) -> any DisplayPreparedItem {
        let textWidth = max(1, constraint.width - insets.leading - insets.trailing)
        let layout: TextLayout
        if content.length == 0 {
            layout = .empty
        } else if let old = previous as? Prepared,
            old.content == content,
            old.layout.prepared.options == options
        {
            layout = old.layout.resized(toWidth: textWidth)
        } else {
            layout = TextLayoutEngine.layout(
                content, width: textWidth, options: options,
                previous: (previous as? Prepared)?.layout.prepared)
        }

        let origin = CGPoint(x: insets.leading, y: insets.top)
        let rawHeight = max(1, ceil(insets.top + layout.size.height + insets.bottom))
        let height = constraint.maxHeight.map { min(rawHeight, max(1, $0)) } ?? rawHeight
        let size = CGSize(width: constraint.width, height: height)
        let shape: DisplayBackgroundShape? =
            if backgroundColor != nil || (borderWidth > 0 && borderColor != nil) {
                DisplayBackgroundShape(
                    frame: CGRect(origin: .zero, size: size),
                    fill: backgroundColor ?? .clear,
                    cornerRadius: cornerRadius,
                    borderWidth: borderWidth,
                    borderColor: borderColor)
            } else {
                nil
            }

        return Prepared(
            content: content,
            layout: layout,
            origin: origin,
            size: size,
            backgroundShape: shape,
            isSelectable: isSelectable)
    }

    struct Prepared: SelectablePreparedItem {
        let content: StyledText
        let layout: TextLayout
        let origin: CGPoint
        let size: CGSize
        let backgroundShape: DisplayBackgroundShape?
        let isSelectable: Bool

        var retainedBytes: Int { layout.retainedBytes }

        var textSegments: [TextSegment] {
            isSelectable && layout.length > 0
                ? [TextSegment(layout: layout, origin: origin, start: 0)] : []
        }

        func paintedBounds(in itemSize: CGSize) -> CGRect {
            Self.tightTextBounds(layout, at: origin, in: itemSize)
        }

        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            guard layout.length > 0 else { return }
            TextRenderer.draw(
                layout, at: origin, clip: clip, colors: displayContext.colors, in: context)
        }

        func unchangedHeight(from previous: any DisplayPreparedItem) -> CGFloat {
            guard let old = previous as? Prepared,
                old.origin == origin,
                old.size.width == size.width
            else { return 0 }
            let unchanged = TextDiff.unchangedHeight(old.layout, layout)
            return unchanged == .infinity ? .infinity : origin.y + unchanged
        }
    }
}
