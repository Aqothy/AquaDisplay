public import AquaText
import CoreGraphics
import Foundation

#if os(macOS)
    public import AppKit
    /// Native view base class for the current platform (`NSView` on macOS, `UIView` on iOS).
    public typealias DisplayPlatformView = NSView
    /// Native scroll view class for the current platform (`NSScrollView` on macOS, `UIScrollView` on iOS).
    public typealias DisplayPlatformScrollView = NSScrollView
#else
    public import UIKit
    /// Native view base class for the current platform (`NSView` on macOS, `UIView` on iOS).
    public typealias DisplayPlatformView = UIView
    /// Native scroll view class for the current platform (`NSScrollView` on macOS, `UIScrollView` on iOS).
    public typealias DisplayPlatformScrollView = UIScrollView
#endif

/// A custom action appended to the platform text selection context menu.
public struct DisplayMenuAction {
    public let title: String
    /// Optional SF Symbol name displayed alongside ``title``.
    public let systemImage: String?
    public let action: @MainActor () -> Void

    public init(title: String, systemImage: String? = nil, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }
}

/// Describes a native view slot positioned over an item and managed by a ``DisplayOverlayProvider``.
///
/// Return slots from ``OverlayPreparedItem/overlaySlots()`` to host interactive platform controls
/// (such as copy buttons, badges, or active inline editors) without building a view tree for every
/// item.
public struct DisplayOverlaySlot: Sendable {
    /// Stable identifier within the owning item so updates reuse the mounted view without flashing.
    public let id: String
    /// Pool key passed to ``DisplayOverlayProvider/makeOverlayView(reuseIdentifier:)`` for recycling.
    public let reuseIdentifier: String
    /// Placement frame in the owning item's top-down coordinate space.
    public let frame: CGRect
    /// Arbitrary `Sendable` data forwarded to ``DisplayOverlayProvider/configureOverlayView(_:for:)``.
    public let payload: any Sendable
    /// Whether it is in a line of text, and so comes after the words before it.
    var isInText = false

    public init(id: String, reuseIdentifier: String, frame: CGRect, payload: any Sendable) {
        self.id = id
        self.reuseIdentifier = reuseIdentifier
        self.frame = frame
        self.payload = payload
    }
}

/// Factory and recycling delegate for native overlay views declared by ``OverlayPreparedItem``.
///
/// Attach a provider to ``DisplayView/overlayProvider``, `DisplayDocumentView.overlayProvider`,
/// or `DisplayScrollView.overlayProvider`. Views are pooled by `reuseIdentifier` and mounted only
/// while their owning item is near the viewport.
@MainActor
public protocol DisplayOverlayProvider: AnyObject {
    /// Creates a new native view for `reuseIdentifier` when the reuse pool is empty.
    func makeOverlayView(reuseIdentifier: String) -> DisplayPlatformView
    /// Updates `view` to reflect `slot.payload` and any visual state before display.
    func configureOverlayView(_ view: DisplayPlatformView, for slot: DisplayOverlaySlot)
    /// Resets transient state on `view` before it enters the reuse pool.
    func prepareOverlayViewForReuse(_ view: DisplayPlatformView, reuseIdentifier: String)
}

extension DisplayOverlayProvider {
    public func prepareOverlayViewForReuse(_ view: DisplayPlatformView, reuseIdentifier: String) {}
}

/// A rounded, optionally bordered background drawn as a lightweight `CALayer` behind item bands.
///
/// Returning a `DisplayBackgroundShape` from ``DisplayPreparedItem/backgroundShape`` avoids
/// allocating `IOSurface` pixels for solid or bordered card fills, and updates immediately on
/// Light/Dark appearance switches without re-rasterizing bands.
public struct DisplayBackgroundShape: Equatable, Sendable {
    /// Shape bounds in the owning item's top-down coordinate space.
    public var frame: CGRect
    public var fill: TextColor
    public var cornerRadius: CGFloat
    public var borderWidth: CGFloat
    public var borderColor: TextColor?

    public init(
        frame: CGRect,
        fill: TextColor,
        cornerRadius: CGFloat = 0,
        borderWidth: CGFloat = 0,
        borderColor: TextColor? = nil
    ) {
        self.frame = frame
        self.fill = fill
        self.cornerRadius = cornerRadius
        self.borderWidth = borderWidth
        self.borderColor = borderColor
    }
}

/// A horizontally scrollable sub-region mounted inside an item (for example wide code blocks or tables).
///
/// Return this from ``ScrollableRegionPreparedItem/scrollableRegion``. The platform host mounts a
/// pooled horizontal scroll view over ``frame``, rasterizes ``content`` in sparse 2D tiles, and
/// preserves horizontal scroll offsets in ``DisplayController/scrollableRegionOffsets``.
public struct DisplayScrollableRegion: Sendable {
    public let content: any DisplayPreparedItem
    /// Viewport frame of the scroller in the owning item's top-down coordinate space.
    public let frame: CGRect
    public let contentWidth: CGFloat

    public init(content: any DisplayPreparedItem, frame: CGRect, contentWidth: CGFloat) {
        self.content = content
        self.frame = frame
        self.contentWidth = contentWidth
    }
}

/// Accessibility summary returned by ``AccessibleDisplayItem`` for VoiceOver.
public struct DisplayAccessibilityDescriptor: Equatable, Sendable {
    public enum Role: Equatable, Sendable {
        case staticText
        /// Expandable disclosure element that triggers `onTapItem` when activated.
        case disclosure(isExpanded: Bool)
        /// Image element announced with the platform image accessibility role/trait.
        case image
        /// Title of a section, from level 1 to 6, which VoiceOver can go to from the one before it.
        case heading(level: Int)
    }

    public let label: String
    public let role: Role

    public init(label: String, role: Role = .staticText) {
        self.label = label
        self.role = role
    }
}

/// The item's prior prepared output passed to ``DisplayItem/prepare(for:context:previous:)``.
///
/// Distinguishing a pure constraint change (``.resized``) from a content update (``.updated``)
/// prevents items from accidentally resizing stale content when their text or data changed.
public enum DisplayPreviousPrepared: Sendable {
    /// Content and theme did not change — only the layout constraint (such as width) changed, so
    /// width-independent state can be resized directly.
    case resized(any DisplayPreparedItem)
    /// Content changed under the same theme — reuse unchanged prefixes (for example via
    /// `PreparedText(_:options:previous:)`) rather than resizing directly.
    case updated(any DisplayPreparedItem)

    /// The underlying prepared item regardless of whether content changed.
    public var item: any DisplayPreparedItem {
        switch self {
        case .resized(let prepared), .updated(let prepared): prepared
        }
    }
}

/// An immutable value describing one virtualized item displayed by a ``DisplayController``.
///
/// Conform to `DisplayItem` (and optionally ``SelectableDisplayItem``, ``AccessibleDisplayItem``,
/// or ``ExpandableDisplayItem``) to define custom rows or cards. ``prepare(for:context:previous:)``
/// runs off the main thread on ``DisplayController``'s layout queue and must not touch UIKit or
/// AppKit view state.
public protocol DisplayItem: Sendable {
    /// Stable identifier unique among items currently in the controller.
    var id: String { get }
    /// Logical group identifier used for scroll anchoring and measured-size grouping.
    ///
    /// Defaults to ``id``. Items produced by expanding a single ``ExpandableDisplayItem`` should
    /// share the placeholder's `groupID` so scroll position and selection survive expansion.
    var groupID: String { get }
    /// Optional group identifier used by ``DisplayController/selectCurrentGroup()`` to select all
    /// items belonging to one logical unit (such as a single chat message).
    var selectionGroupID: String? { get }
    /// Returns whether `other` has the same visual and layout content as `self`.
    ///
    /// Automatically implemented when `Self` conforms to `Equatable`. Returning `true` lets
    /// ``DisplayController`` keep existing prepared layouts and avoid redundant work across
    /// ``DisplayController/setItems(_:measuredSizes:)`` calls.
    func isContentEqual(to other: any DisplayItem) -> Bool
    /// Fast, synchronous size estimate used before ``prepare(for:context:previous:)`` completes.
    ///
    /// Called on the main thread for offscreen items. Keep this O(1) and avoid text shaping.
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize
    /// Computes exact geometry and prepares drawing state for `constraint`.
    ///
    /// Invoked off the main thread (and synchronously for visible items during live resize).
    /// When `previous` is ``DisplayPreviousPrepared/resized(_:)``, content and theme match this
    /// item so width-independent state can be resized directly (for example via
    /// `TextLayout.resized(toWidth:)`). When `previous` is ``DisplayPreviousPrepared/updated(_:)``,
    /// content changed under the same theme so you can incrementally reuse unchanged prefixes
    /// (for example via `PreparedText(_:options:previous:)`).
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem
}

extension DisplayItem {
    public var groupID: String { id }
    public var selectionGroupID: String? { nil }
}

extension DisplayItem where Self: Equatable {
    public func isContentEqual(to other: any DisplayItem) -> Bool {
        guard let other = other as? Self else { return false }
        return self == other
    }
}

/// Opt-in capability for a ``DisplayItem`` that participates in native cross-item text selection.
///
/// The prepared item returned by ``DisplayItem/prepare(for:context:previous:)`` must also conform
/// to ``SelectablePreparedItem``.
public protocol SelectableDisplayItem: DisplayItem {
    /// Whether this item currently exposes selectable text. Defaults to `true`.
    var isSelectable: Bool { get }
    /// UTF-16 length of the item's selectable text before preparation, or `nil` if not selectable.
    ///
    /// Used to maintain cross-item selection ranges and scroll offsets before offscreen items are
    /// prepared.
    func selectableUTF16Length(context: DisplayContext) -> Int?
    /// Plain selectable string of the item before preparation, or `nil` if not selectable.
    ///
    /// Called during Select All or Copy when an item has not yet been prepared.
    func selectableText(context: DisplayContext) -> String?
    /// What Copy puts after this item's text when more selected text follows. Defaults to
    /// ``CopyBreak/line``.
    var copyBreak: CopyBreak { get }
    /// The text Copy takes from `range` (UTF-16 offsets) of this item's selectable `text`.
    ///
    /// Defaults to that slice. Override where line breaks inside the item separate paragraphs, so
    /// they copy as blank lines the way ``copyBreak`` sets items apart.
    func copiedText(_ range: Range<Int>, of text: String, context: DisplayContext) -> String
}

extension SelectableDisplayItem {
    public var isSelectable: Bool { true }
    public var copyBreak: CopyBreak { .line }

    public func copiedText(_ range: Range<Int>, of text: String, context: DisplayContext) -> String {
        guard !range.isEmpty else { return "" }
        let utf16 = text.utf16
        if range.lowerBound == 0, range.upperBound == utf16.count { return text }
        return String(
            text[
                utf16.index(
                    utf16.startIndex, offsetBy: range.lowerBound)..<utf16.index(
                        utf16.startIndex, offsetBy: range.upperBound)])
    }
}

/// What Copy puts after an item's text, as Chrome copies blocks: a line break between two items,
/// and a blank line after a paragraph (`<p>`) once some text was copied. An item that copies no
/// text adds nothing. (`TextIterator::ExitNode` and `ShouldEmitExtraNewlineForNode` in Chromium's
/// third_party/blink/renderer/core/editing/iterators/text_iterator.cc.)
public enum CopyBreak: Sendable {
    /// A line break, as after headings, list items, code blocks, and table rows.
    case line
    /// A blank line, as after a paragraph.
    case paragraph
}

/// Opt-in capability for a lightweight placeholder item that lazily expands into one or more
/// concrete items off the main thread when scrolled near the viewport.
///
/// Use this for expensive records (such as long Markdown documents) that should stay collapsed
/// until needed. Every expanded child should share the placeholder's ``DisplayItem/groupID``.
public protocol ExpandableDisplayItem: DisplayItem {
    /// Expands this placeholder into concrete items off the main thread.
    func expand(context: DisplayContext) -> [any DisplayItem]
    /// Returns the selectable text of the items ``expand(context:)`` returns, joined by `"\n"`,
    /// without building them, or `nil` to fall back to ``SelectableDisplayItem/selectableText(context:)``.
    ///
    /// Called when selecting across an unexpanded placeholder (for example after Select All). Copy
    /// then takes the text as those items copy it, so it reads the same before and after expansion.
    func renderedSelectableText(context: DisplayContext) -> String?
}

extension ExpandableDisplayItem {
    public func renderedSelectableText(context: DisplayContext) -> String? { nil }
}

/// Opt-in capability for a ``DisplayItem`` that supplies a custom VoiceOver descriptor.
///
/// Items that do not conform fall back to their selectable text (if any) with the `.staticText`
/// role.
public protocol AccessibleDisplayItem: DisplayItem {
    /// Returns the VoiceOver descriptor for this item, or `nil` to omit it from accessibility.
    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor?
}
