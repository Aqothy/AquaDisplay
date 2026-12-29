#if os(iOS)
    import UIKit

    /// Scrolls while a selection handle is held near the top or bottom, which UIKit does only in its own text views. The
    /// gestures, handles, and highlight stay UIKit's: this moves the text under the finger, and takes the selection
    /// along. As there, a long press that goes on as a drag doesn't scroll.
    @MainActor
    final class SelectionEdgeScroller: NSObject {
        private static let edgeHeight: CGFloat = 44
        /// In points a second, with the finger at the very edge.
        private static let topSpeed: CGFloat = 900

        private weak var list: DisplayScrollView?
        private weak var gesture: UIGestureRecognizer?
        private var link: CADisplayLink?

        init(_ list: DisplayScrollView, following interaction: UITextInteraction) {
            self.list = list
            super.init()
            // UIKit has no constant for the name. Without this gesture there is no scrolling, and `testHandleAtTheEdgeScrolls` fails.
            gesture = interaction.gesturesForFailureRequirements.first { $0.name == "UITextInteractionNameRangeAdjustment" }
            gesture?.addTarget(self, action: #selector(handleMoved(_:)))
        }

        @objc private func handleMoved(_ gesture: UIGestureRecognizer) {
            guard gesture.state != .changed else { return }
            link?.invalidate()
            link = nil
            guard let list else { return }
            list.controller.dragAnchor = nil
            guard gesture.state == .began, let ends = list.controller.orderedSelectionEnds else { return }
            let finger = gesture.location(in: list.contentView)
            func distance(_ end: TextPosition, isLineEnd: Bool) -> CGFloat {
                list.controller.caretRect(for: end, isLineEnd: isLineEnd, scrollX: list.contentView.scrollX)
                    .map { hypot($0.midX - finger.x, $0.midY - finger.y) } ?? .infinity
            }
            // The handle under the finger moves. The other end stays on its characters while text is streamed in.
            let movesStart = distance(ends.start, isLineEnd: false) < distance(ends.end, isLineEnd: true)
            list.controller.dragAnchor = DisplaySelection(caret: movesStart ? ends.end : ends.start)
            link = CADisplayLink(target: self, selector: #selector(scroll(_:)))
            link?.add(to: .main, forMode: .common)
        }

        @objc private func scroll(_ link: CADisplayLink) {
            guard let list, let gesture, let fixed = list.controller.dragAnchor?.anchor else { return }
            let area = list.bounds.inset(by: list.adjustedContentInset).insetBy(dx: 0, dy: Self.edgeHeight)
            let y = gesture.location(in: list).y
            let past = y - min(max(y, area.minY), area.maxY)
            guard past != 0 else { return }
            let speed = min(max(past / Self.edgeHeight, -1), 1) * Self.topSpeed
            list.setViewportTop(list.viewportTop + speed * (link.targetTimestamp - link.timestamp))
            // Also when that didn't scroll: a list that follows its end moves the text by itself.
            guard
                let focus = list.controller.textPosition(
                    atDocumentPoint: gesture.location(in: list.contentView), scrollX: list.contentView.scrollX),
                focus != fixed
            else { return }
            list.controller.setSelection(DisplaySelection(anchor: fixed, focus: focus))
        }
    }
#endif
