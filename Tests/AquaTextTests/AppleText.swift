import Foundation

@testable import AquaText

#if canImport(AppKit)
    import AppKit
    private typealias PlatformFont = NSFont
#else
    import UIKit
    private typealias PlatformFont = UIFont
#endif

extension StyledText {
    /// The fonts and links of `attributed`, to compare a text with Apple's views.
    init(_ attributed: NSAttributedString, font: TextFont) {
        self.init()
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attributes, range, _ in
            let url = attributes[.link] as? URL ?? (attributes[.link] as? String).flatMap { URL(string: $0) }
            append(
                (attributed.string as NSString).substring(with: range),
                font: (attributes[.font] as? PlatformFont).map { TextFont(font: $0) } ?? font,
                style: TextRunStyle(linkIndex: url.map { link($0) }))
        }
    }
}
