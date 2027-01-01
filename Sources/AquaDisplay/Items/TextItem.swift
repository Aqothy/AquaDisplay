public import AquaText
public import CoreGraphics
import Foundation

/// Text in a row of its own, with selection, copying, and VoiceOver.
///
/// It lays out only what changed when its text grows or the column gets another width.
public struct TextItem: SelectableDisplayItem, AccessibleDisplayItem, Equatable {
    public let id: String
    public var groupID: String
    public var selectionGroupID: String?
    public var content: StyledText
    public var options: TextLayoutOptions
    public var insets: DisplayEdgeInsets
    /// The background and border of a card or bubble around the text.
    public var backgroundColor: TextColor?
    public var cornerRadius: CGFloat = 0
    public var borderWidth: CGFloat = 0
    public var borderColor: TextColor?
    public var isSelectable = true
    public var copyBreak = CopyBreak.line
    /// What VoiceOver says instead of the text.
    public var accessibilityLabel: String?

    public init(
        id: String, styledText: StyledText, options: TextLayoutOptions = TextLayoutOptions(),
        insets: DisplayEdgeInsets = .zero
    ) {
        self.id = id
        groupID = id
        content = styledText
        self.options = options
        self.insets = insets
    }

    public init(
        id: String, text: String, font: TextFont = .system(), color: TextColor = .primary,
        alignment: TextAlignment = .natural, options: TextLayoutOptions = TextLayoutOptions(),
        insets: DisplayEdgeInsets = .zero
    ) {
        self.init(
            id: id, styledText: StyledText(text, font: font, style: TextRunStyle(color: color), alignment: alignment),
            options: options, insets: insets)
    }

    public func selectableUTF16Length(context: DisplayContext) -> Int? {
        isSelectable ? content.length : nil
    }

    public func selectableText(context: DisplayContext) -> String? {
        isSelectable ? content.text : nil
    }

    public func copiedText(_ range: Range<Int>, of text: String, context: DisplayContext) -> String {
        content.plainText(in: range)
    }

    public func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        let label = accessibilityLabel ?? content.plainText()
        return label.isEmpty ? nil : DisplayAccessibilityDescriptor(label: label)
    }

    public func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        let textWidth = max(1, constraint.width - insets.leading - insets.trailing)
        let font = content.runs.first?.font ?? .system()
        let lineHeight = options.fixedLineHeight ?? (font.lineHeight + options.lineSpacing)
        let lines = max(0, content.length - 1) / content.lineLength(width: textWidth) + 1
        return CGSize(
            width: constraint.width, height: max(1, ceil(insets.top + CGFloat(lines) * lineHeight + insets.bottom)))
    }

    public func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        let textWidth = max(1, constraint.width - insets.leading - insets.trailing)
        let layout: TextLayout =
            if case .resized(let prev as Prepared) = previous {
                prev.layout.resized(toWidth: textWidth)
            } else {
                TextLayoutEngine.layout(
                    content, width: textWidth, options: options,
                    previous: (previous?.item as? Prepared)?.layout.prepared)
            }
        let origin = CGPoint(x: insets.leading, y: insets.top)
        let size = CGSize(width: constraint.width, height: max(1, ceil(insets.top + layout.size.height + insets.bottom)))
        let hasShape = backgroundColor != nil || borderWidth > 0 && borderColor != nil
        return Prepared(
            layout: layout, origin: origin, size: size,
            backgroundShape: !hasShape
                ? nil
                : DisplayBackgroundShape(
                    frame: CGRect(origin: .zero, size: size), fill: backgroundColor ?? .clear, cornerRadius: cornerRadius,
                    borderWidth: borderWidth, borderColor: borderColor),
            isSelectable: isSelectable,
            attachments: TextAttachmentSlots([TextSegment(layout: layout, origin: origin, start: 0)]))
    }

    struct Prepared: SelectablePreparedItem, ImagePreparedItem, OverlayPreparedItem {
        let layout: TextLayout
        let origin: CGPoint
        let size: CGSize
        let backgroundShape: DisplayBackgroundShape?
        let isSelectable: Bool
        let attachments: TextAttachmentSlots

        var retainedBytes: Int { layout.retainedBytes }

        func imageSlots() -> [DisplayImageSlot] { attachments.images }

        func overlaySlots() -> [DisplayOverlaySlot] { attachments.overlays }

        var textSegments: [TextSegment] {
            isSelectable && layout.length > 0
                ? [TextSegment(layout: layout, origin: origin, start: 0)] : []
        }

        func paintedBounds(in itemSize: CGSize) -> CGRect {
            Self.tightTextBounds(layout, at: origin, in: itemSize)
        }

        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            draw(in: context, clip: clip, colors: displayContext.colors, isBlank: false)
        }

        func draw(in context: CGContext, clip: CGRect, colors: any TextColorResolving, isBlank: Bool) {
            guard layout.length > 0 else { return }
            TextRenderer.draw(layout, at: origin, clip: clip, colors: colors, in: context, isBlank: isBlank)
        }

        func unchangedHeight(from previous: any DisplayPreparedItem) -> CGFloat {
            guard let old = previous as? Prepared, old.origin == origin else { return 0 }
            let unchanged = TextDiff.unchangedHeight(old.layout, layout)
            if old.size.height != size.height {
                let textLimit = unchanged == .infinity ? .infinity : origin.y + unchanged
                return min(textLimit, min(old.size.height, size.height))
            }
            return unchanged == .infinity ? .infinity : origin.y + unchanged
        }
    }
}
