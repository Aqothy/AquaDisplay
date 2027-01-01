import CoreGraphics
public import Foundation

/// What the reader opened a menu on: an item, or a link or an image in it.
public struct DisplayMenuTarget: Sendable {
    public let itemID: String
    public let link: URL?
    public let image: DisplayImageSlot?
}

extension DisplayController {
    /// Where a menu is opened, in document coordinates.
    struct MenuPlace {
        let target: DisplayMenuTarget
        /// A link can go on over several lines.
        let rects: [CGRect]
        var cornerRadius: CGFloat = 0

        func rects(in visible: CGRect) -> [CGRect] { rects.map { $0.intersection(visible) }.filter { !$0.isEmpty } }
    }

    /// What is at `point` that the app can give a menu: a link, an image, or else the item, all of it or its background.
    func menuPlace(at point: CGPoint) -> MenuPlace? {
        guard let index = layout.index(at: point), let content = preparedEntry(forItemAt: index)?.content else { return nil }
        let (id, origin) = (items[index].id, layout.frame(forItemAt: index).origin)
        if let text = textItem(at: point), let link = text.content.link(at: text.point) {
            let offset = text.content.characterOffset(at: text.point)
            let range = text.content.linkRanges.first { link in offset.map(link.range.contains) == true }?.range
            return MenuPlace(
                target: DisplayMenuTarget(itemID: id, link: link, image: nil), rects: range.map { rects(of: $0, inItemAt: index) } ?? [])
        }
        if let image = imageSlot(inItem: id, at: CGPoint(x: point.x - origin.x, y: point.y - origin.y)) {
            return MenuPlace(
                target: DisplayMenuTarget(itemID: id, link: nil, image: image),
                rects: [image.frame.offsetBy(dx: origin.x, dy: origin.y)], cornerRadius: image.cornerRadius)
        }
        let shape = content.backgroundShape
        let rect = (shape?.frame ?? CGRect(origin: .zero, size: content.size)).offsetBy(dx: origin.x, dy: origin.y)
        guard rect.contains(point) else { return nil }
        return MenuPlace(
            target: DisplayMenuTarget(itemID: id, link: nil, image: nil), rects: [rect], cornerRadius: shape?.cornerRadius ?? 0)
    }
}
