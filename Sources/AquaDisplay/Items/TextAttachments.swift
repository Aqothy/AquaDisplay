public import AquaText
public import CoreGraphics

/// An image in a line of text: the content of a `TextAttachment`.
public struct AttachedImage: TextAttachmentContent {
    public let source: DisplayImageSource
    public let contentMode: DisplayImageContentMode
    /// Shown while loading.
    public let placeholderColor: TextColor?
    public let cornerRadius: CGFloat

    public init(
        source: DisplayImageSource, contentMode: DisplayImageContentMode = .aspectFill, placeholderColor: TextColor? = nil,
        cornerRadius: CGFloat = 0
    ) {
        self.source = source
        self.contentMode = contentMode
        self.placeholderColor = placeholderColor
        self.cornerRadius = cornerRadius
    }
}

/// A native view in a line of text, which the ``DisplayOverlayProvider`` makes: the content of a `TextAttachment`.
///
/// For what only opens something, a link on a `TextAttachmentDrawing` is lighter.
public struct AttachedView<Payload: Hashable & Sendable>: TextAttachmentContent, AttachedViewContent {
    public let reuseIdentifier: String
    public let payload: Payload

    public init(reuseIdentifier: String, payload: Payload) {
        self.reuseIdentifier = reuseIdentifier
        self.payload = payload
    }

    func slot(id: String, frame: CGRect) -> DisplayOverlaySlot {
        DisplayOverlaySlot(id: id, reuseIdentifier: reuseIdentifier, frame: frame, payload: payload)
    }
}

private protocol AttachedViewContent {
    func slot(id: String, frame: CGRect) -> DisplayOverlaySlot
}

/// The images and views in the lines of an item's text, for ``ImagePreparedItem`` and ``OverlayPreparedItem``.
///
/// ``TextItem`` shows them by itself. An item of your own makes this in ``DisplayItem/prepare(for:context:previous:)``,
/// and gives `StyledText.plainText(in:)` as its ``SelectableDisplayItem/copiedText(_:of:context:)`` and accessibility label.
public struct TextAttachmentSlots: Sendable {
    public private(set) var images: [DisplayImageSlot] = []
    public private(set) var overlays: [DisplayOverlaySlot] = []

    public init(_ segments: [TextSegment]) {
        var count = 0
        for segment in segments {
            for placed in segment.layout.attachments {
                // Text can grow and change around it, so it is known by its place among the others.
                let id = "attachment-\(count)"
                // Text ends anywhere, but layers and views blur between pixels.
                let origin = CGPoint(
                    x: (placed.frame.minX + segment.origin.x).rounded(), y: (placed.frame.minY + segment.origin.y).rounded())
                let frame = CGRect(origin: origin, size: placed.frame.size)
                count += 1
                switch placed.attachment.content {
                case let image as AttachedImage:
                    var slot = DisplayImageSlot(
                        id: id, frame: frame, source: image.source, contentMode: image.contentMode,
                        placeholderColor: image.placeholderColor, cornerRadius: image.cornerRadius)
                    slot.isInText = true
                    images.append(slot)
                case let view as any AttachedViewContent:
                    var slot = view.slot(id: id, frame: frame)
                    slot.isInText = true
                    overlays.append(slot)
                default: break
                }
            }
        }
    }
}
