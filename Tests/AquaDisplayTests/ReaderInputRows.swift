import Synchronization

@testable import AquaDisplay
@testable import AquaText

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

struct RoleItem: AccessibleDisplayItem, Equatable {
    let id: String
    let descriptor: DisplayAccessibilityDescriptor

    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? { descriptor }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 20)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem { EmptyPreparedItem(width: constraint.width, height: 20) }
}

/// A message with buttons at its end.
struct ChatRow: AccessibleDisplayItem, Equatable {
    let id: String
    /// At a width of 200. Narrower, it is taller, as text is.
    let height: CGFloat
    let buttons: Int
    var buttonIDs: [String] { (0..<buttons).map { "\(id), button \($0)" } }

    struct Prepared: OverlayPreparedItem {
        let size: CGSize
        let slots: [DisplayOverlaySlot]
        func overlaySlots() -> [DisplayOverlaySlot] { slots }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
    }

    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        DisplayAccessibilityDescriptor(label: id)
    }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 60)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        // Never lower than its buttons, which would then start above it and be read first.
        let height = max(20, (height * 200 / constraint.width).rounded())
        return Prepared(
            size: CGSize(width: constraint.width, height: height),
            slots: buttonIDs.enumerated().map { index, id in
                DisplayOverlaySlot(
                    id: id, reuseIdentifier: "button",
                    frame: CGRect(x: CGFloat(index) * 40, y: height - 16, width: 30, height: 14), payload: id)
            })
    }
}

/// A button that says its slot.
final class Buttons: DisplayOverlayProvider {
    func makeOverlayView(reuseIdentifier: String) -> DisplayPlatformView {
        #if os(macOS)
            NSButton()
        #else
            UIButton()
        #endif
    }
    func configureOverlayView(_ view: DisplayPlatformView, for slot: DisplayOverlaySlot) {
        #if os(macOS)
            (view as? NSButton)?.title = slot.id
        #else
            view.accessibilityLabel = slot.id
        #endif
    }
}

/// A row that is taller in a narrower view, and with each version of the theme.
struct GrowingRow: DisplayItem, Equatable {
    let id: String
    var estimate: CGFloat = 50
    var group: String?
    var groupID: String { group ?? id }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: estimate)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(
            width: constraint.width, height: (40_000 / constraint.width).rounded() + CGFloat(context.appearance.themeVersion * 60))
    }
}

/// A placeholder for three rows, which are much taller.
struct GrowingRows: ExpandableDisplayItem, Equatable {
    let id: String
    let estimate: CGFloat

    func expand(context: DisplayContext) -> [any DisplayItem] {
        (0..<3).map { GrowingRow(id: "\(id).\($0)", estimate: estimate, group: id) }
    }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: estimate)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(width: constraint.width, height: estimate)
    }
}

/// An item that counts how often it is prepared and drawn. Each revision changes its last 10 points.
struct CountedItem: DisplayItem {
    final class Count: Sendable {
        /// How often each item was.
        let prepared = Mutex<[String: Int]>([:])
        let drawn = Mutex(0)
    }

    struct Prepared: DisplayPreparedItem {
        let size: CGSize
        let count: Count
        let revision: Int

        func paintedBounds(in itemSize: CGSize) -> CGRect {
            CGRect(x: 0, y: 0, width: itemSize.width - CGFloat(revision), height: itemSize.height)
        }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            count.drawn.withLock { $0 += 1 }
        }
        func unchangedHeight(from previous: any DisplayPreparedItem) -> CGFloat { size.height - 10 }
    }

    let id: String
    let count: Count
    var height: CGFloat = 20
    var revision = 0

    func isContentEqual(to other: any DisplayItem) -> Bool { (other as? CountedItem)?.revision == revision }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: height)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        count.prepared.withLock { $0[id, default: 0] += 1 }
        return Prepared(size: CGSize(width: constraint.width, height: height), count: count, revision: revision)
    }
}

/// A row of one color, drawn into its bitmap as text is.
struct ColorRow: DisplayItem, Equatable {
    let id: String
    let color: CGColor

    struct Prepared: DisplayPreparedItem {
        let size: CGSize
        let color: CGColor
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            context.setFillColor(color)
            context.fill(clip)
        }
    }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 40)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        Prepared(size: estimatedSize(for: constraint, context: context), color: color)
    }
}
