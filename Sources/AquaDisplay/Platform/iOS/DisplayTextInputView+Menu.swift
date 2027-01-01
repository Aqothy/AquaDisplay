#if os(iOS)
    import UIKit

    extension UIAction {
        convenience init(_ action: DisplayMenuAction) {
            self.init(title: action.title, image: action.systemImage.flatMap { UIImage(systemName: $0) }) { _ in action.action() }
        }
    }

    /// A long press shows the menu of ``DisplayView/itemMenu``. Where there is none, UIKit's text interaction selects a word.
    extension DisplayTextInputView: UIContextMenuInteractionDelegate {
        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            guard let list, let place = controller?.menuPlace(at: location) else { return nil }
            let actions = list.menuActions(on: place)
            guard !actions.isEmpty else { return nil }
            return UIContextMenuConfiguration(actionProvider: { _ in UIMenu(children: actions.map(UIAction.init)) })
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
            highlightPreviewForItemWithIdentifier identifier: any NSCopying
        ) -> UITargetedPreview? {
            guard let list, let place = controller?.menuPlace(at: interaction.location(in: self)) else { return nil }
            // The view itself would take all other rows along. What is off screen has nothing to show.
            let rects = place.rects.map { $0.intersection(list.bounds) }
            let box = rects.reduce(CGRect.null) { $0.union($1) }
            guard !box.isEmpty, let snapshot = resizableSnapshotView(from: box, afterScreenUpdates: false, withCapInsets: .zero)
            else { return nil }
            let parameters: UIPreviewParameters
            if place.target.link == nil {
                parameters = UIPreviewParameters()
                parameters.visiblePath = UIBezierPath(roundedRect: snapshot.bounds, cornerRadius: place.cornerRadius)
            } else {
                parameters = UIPreviewParameters(
                    textLineRects: rects.map { NSValue(cgRect: $0.offsetBy(dx: -box.minX, dy: -box.minY)) })
            }
            return UITargetedPreview(
                view: snapshot, parameters: parameters, target: UIPreviewTarget(container: self, center: CGPoint(x: box.midX, y: box.midY)))
        }
    }
#endif
