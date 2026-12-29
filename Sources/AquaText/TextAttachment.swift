public import CoreGraphics
import CoreText

/// Room in a line of text for something that isn't text, such as an image, a formula, or a button.
///
/// Add it by ``StyledText/append(_:font:style:)``. It takes the place of one character: lines wrap around it, grow with
/// it, and are selected with it. One that is wider than the lines sticks out of them. ``TextLayout/attachments`` tells where it ended up.
public struct TextAttachment: Hashable, Sendable {
    /// The character that has the attachment.
    static let character = "\u{FFFC}"

    public let size: CGSize
    /// How far it reaches below the baseline. A negative one leaves space above it.
    public let descent: CGFloat
    /// What it is copied and read aloud as, such as an image's description or a formula's source.
    public let text: String
    /// What to show there. ``TextRenderer`` draws a ``TextAttachmentDrawing``, and leaves room for any other.
    public let content: (any TextAttachmentContent)?

    public init(size: CGSize, descent: CGFloat = 0, text: String = "", content: (any TextAttachmentContent)? = nil) {
        func finite(_ value: CGFloat) -> CGFloat { value.isFinite ? value : 0 }
        self.size = CGSize(width: max(0, finite(size.width)), height: max(0, finite(size.height)))
        self.descent = finite(descent)
        self.text = text
        self.content = content
    }

    /// Creates an attachment whose middle is level with the middle of the capital letters of `font`.
    public init(size: CGSize, centeredIn font: TextFont, text: String = "", content: (any TextAttachmentContent)? = nil) {
        self.init(size: size, descent: (size.height - CTFontGetCapHeight(font.font)) / 2, text: text, content: content)
    }

    public static func == (lhs: TextAttachment, rhs: TextAttachment) -> Bool {
        func erased(_ content: (any TextAttachmentContent)?) -> AnyHashable? { content.map { AnyHashable($0) } }
        return lhs.size == rhs.size && lhs.descent == rhs.descent && lhs.text == rhs.text
            && erased(lhs.content) == erased(rhs.content)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(size.width)
        hasher.combine(size.height)
        hasher.combine(descent)
        hasher.combine(text)
        if let content { hasher.combine(content) }
    }

    /// Tells Core Text how much room to leave.
    var runDelegate: CTRunDelegate? {
        final class Room {
            let width, ascent, descent: CGFloat
            init(_ attachment: TextAttachment) {
                width = attachment.size.width
                ascent = attachment.size.height - attachment.descent
                descent = attachment.descent
            }
            static func of(_ pointer: UnsafeMutableRawPointer) -> Room { Unmanaged<Room>.fromOpaque(pointer).takeUnretainedValue() }
        }
        var callbacks = CTRunDelegateCallbacks(
            version: kCTRunDelegateVersion1, dealloc: { Unmanaged<Room>.fromOpaque($0).release() },
            getAscent: { Room.of($0).ascent }, getDescent: { Room.of($0).descent }, getWidth: { Room.of($0).width })
        return CTRunDelegateCreate(&callbacks, Unmanaged.passRetained(Room(self)).toOpaque())
    }
}

/// What a ``TextAttachment`` shows. Two that are equal must look the same, as what looks the same isn't drawn again.
public protocol TextAttachmentContent: Hashable, Sendable {}

/// Content that is drawn with the text, such as a formula or an icon.
public protocol TextAttachmentDrawing: TextAttachmentContent {
    /// Draws into `rect` of `context`, whose y increases downward. Called on background threads.
    ///
    /// `color` is the color of the text around it, and `colors` resolves others for the same appearance.
    func draw(in rect: CGRect, of context: CGContext, color: CGColor, colors: any TextColorResolving)
}

/// Where a ``TextAttachment`` is in a ``TextLayout``.
public struct PlacedTextAttachment: Sendable {
    public let attachment: TextAttachment
    /// In layout coordinates, whose origin is at the top left.
    public let frame: CGRect
    /// The UTF-16 offset of its character.
    public let offset: Int
}
