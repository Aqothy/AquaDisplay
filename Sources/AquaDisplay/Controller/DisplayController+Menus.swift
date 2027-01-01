import CoreGraphics
public import Foundation

/// What the reader opened a menu on: an item, or a link or an image in it.
public struct DisplayMenuTarget: Sendable {
    public let itemID: String
    public var link: URL?
    public var image: DisplayImageSlot?
}

extension DisplayController {
    /// Where a menu is opened, in document coordinates.
    struct MenuPlace {
        var target: DisplayMenuTarget
        /// A link can go on over several lines.
        let rects: [CGRect]
        var cornerRadius: CGFloat = 0
    }

    /// What is at `point` that the app can give a menu: a link, an image, or else the item, all of it or its background.
    func menuPlace(at point: CGPoint) -> MenuPlace? {
        guard let (id, local) = itemID(atDocumentPoint: point), let index = itemIndex.index(for: id),
            let content = preparedEntry(forItemID: id)?.content
        else { return nil }
        let origin = layout.frame(forItemAt: index).origin
        var target = DisplayMenuTarget(itemID: id)
        if let link = link(atDocumentPoint: point) {
            target.link = link
            func distance(_ rects: [CGRect]) -> CGFloat {
                rects.map { max($0.minX - point.x, 0, point.x - $0.maxX) + max($0.minY - point.y, 0, point.y - $0.maxY) }.min() ?? .infinity
            }
            let rects = links(inItemAt: index).filter { $0.url == link }.map { textRects($0.range, inItem: id) }
            return MenuPlace(target: target, rects: rects.min { distance($0) < distance($1) } ?? [])
        }
        if let image = imageSlot(inItem: id, at: local) {
            target.image = image
            return MenuPlace(target: target, rects: [image.frame.offsetBy(dx: origin.x, dy: origin.y)], cornerRadius: image.cornerRadius)
        }
        let shape = content.backgroundShape
        let rect = (shape?.frame ?? CGRect(origin: .zero, size: content.size)).offsetBy(dx: origin.x, dy: origin.y)
        return rect.contains(point) ? MenuPlace(target: target, rects: [rect], cornerRadius: shape?.cornerRadius ?? 0) : nil
    }
}
