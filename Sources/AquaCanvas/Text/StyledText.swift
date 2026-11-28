import CoreGraphics
import CoreText
import Foundation

public struct StyledRun: Equatable, Sendable {
    public var range: Range<Int>
    public var font: CanvasFont
    public var style: TextRunStyle
    public var tabInterval: CGFloat

    public init(range: Range<Int>, font: CanvasFont, style: TextRunStyle, tabInterval: CGFloat = 0) {
        self.range = range
        self.font = font
        self.style = style
        self.tabInterval = tabInterval
    }

    public static func == (lhs: StyledRun, rhs: StyledRun) -> Bool {
        lhs.range == rhs.range && lhs.style == rhs.style && lhs.tabInterval == rhs.tabInterval
            && CFEqual(lhs.font.font, rhs.font.font)
    }
}

public struct StyledText: Sendable {
    public static let styleKey = NSAttributedString.Key("AquaCanvasStyleIndex")

    public var text = ""
    public private(set) var length = 0
    public var runs: [StyledRun] = []
    public var paragraphs: [StyledParagraph] = []
    public private(set) var links: [URL] = []
    private var linkIndices: [URL: Int] = [:]

    public init(existingLinks: [URL] = []) {
        guard !existingLinks.isEmpty else { return }
        links = existingLinks
        linkIndices.reserveCapacity(existingLinks.count)
        for (index, url) in existingLinks.enumerated() where linkIndices[url] == nil {
            linkIndices[url] = index
        }
    }

    public mutating func append(_ string: String, font: CanvasFont, style: TextRunStyle, tabInterval: CGFloat = 0) {
        guard !string.isEmpty else { return }
        let start = length
        let count = string.utf16.count
        text += string
        length += count
        if let lastIndex = runs.indices.last,
            runs[lastIndex].range.upperBound == start,
            runs[lastIndex].style == style,
            runs[lastIndex].tabInterval == tabInterval,
            CFEqual(runs[lastIndex].font.font, font.font)
        {
            runs[lastIndex].range = runs[lastIndex].range.lowerBound..<length
        } else {
            runs.append(StyledRun(range: start..<length, font: font, style: style, tabInterval: tabInterval))
        }
    }

    public mutating func setTabInterval(_ interval: CGFloat, in range: NSRange) {
        guard range.length > 0 else { return }
        let lo = range.location
        let hi = NSMaxRange(range)
        for index in runs.indices where runs[index].range.lowerBound >= lo && runs[index].range.upperBound <= hi {
            runs[index].tabInterval = interval
        }
    }

    public mutating func link(_ url: URL) -> Int {
        if let existing = linkIndices[url] { return existing }
        let index = links.count
        links.append(url)
        linkIndices[url] = index
        return index
    }

    public static func attributedSlice(
        of text: NSString,
        range: Range<Int>,
        runs: [StyledRun],
        palette: TextPalette? = nil,
        includeStyleIndex: Bool = false,
        baseWritingDirection: CTWritingDirection? = nil
    ) -> NSAttributedString {
        guard !range.isEmpty else { return NSAttributedString() }
        let sub = text.substring(with: NSRange(location: range.lowerBound, length: range.count))

        var low = 0
        var high = runs.count
        while low < high {
            let mid = (low + high) / 2
            if runs[mid].range.upperBound <= range.lowerBound { low = mid + 1 } else { high = mid }
        }
        guard low < runs.count else { return NSAttributedString(string: sub) }

        let first = runs[low]
        if first.range.lowerBound <= range.lowerBound && first.range.upperBound >= range.upperBound {
            return NSAttributedString(
                string: sub,
                attributes: attributes(
                    for: first, index: low, palette: palette, includeStyleIndex: includeStyleIndex,
                    baseWritingDirection: baseWritingDirection))
        }

        let attributed = NSMutableAttributedString(string: sub)
        var idx = low
        while idx < runs.count, runs[idx].range.lowerBound < range.upperBound {
            let run = runs[idx]
            let segLo = max(run.range.lowerBound, range.lowerBound)
            let segHi = min(run.range.upperBound, range.upperBound)
            if segLo < segHi {
                let attrs = attributes(
                    for: run, index: idx, palette: palette, includeStyleIndex: includeStyleIndex,
                    baseWritingDirection: baseWritingDirection)
                attributed.addAttributes(attrs, range: NSRange(location: segLo - range.lowerBound, length: segHi - segLo))
            }
            idx += 1
        }
        return attributed
    }

    private static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
    private static let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
    private static let paraKey = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)

    private static func attributes(
        for run: StyledRun,
        index: Int,
        palette: TextPalette?,
        includeStyleIndex: Bool,
        baseWritingDirection: CTWritingDirection?
    ) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [fontKey: run.font.font]
        if let palette, let cgColor = palette.color(run.style.color) {
            attrs[colorKey] = cgColor
        }
        if includeStyleIndex {
            attrs[Self.styleKey] = NSNumber(value: index)
        }
        if let pStyle = paragraphStyle(tabInterval: run.tabInterval, baseWritingDirection: baseWritingDirection) {
            attrs[paraKey] = pStyle
        }
        return attrs
    }

    private nonisolated(unsafe) static let ltrParagraphStyle: CTParagraphStyle = makeParagraphStyle(
        tabInterval: 0, baseWritingDirection: .leftToRight)
    private nonisolated(unsafe) static let rtlParagraphStyle: CTParagraphStyle = makeParagraphStyle(
        tabInterval: 0, baseWritingDirection: .rightToLeft)

    private static func paragraphStyle(
        tabInterval: CGFloat, baseWritingDirection: CTWritingDirection?
    ) -> CTParagraphStyle? {
        if tabInterval <= 0 {
            guard let dir = baseWritingDirection else { return nil }
            switch dir {
            case .leftToRight: return ltrParagraphStyle
            case .rightToLeft: return rtlParagraphStyle
            default: return makeParagraphStyle(tabInterval: 0, baseWritingDirection: dir)
            }
        }
        return makeParagraphStyle(tabInterval: tabInterval, baseWritingDirection: baseWritingDirection)
    }

    public static func tabParagraphStyle(interval: CGFloat) -> CTParagraphStyle {
        makeParagraphStyle(tabInterval: interval, baseWritingDirection: nil)
    }

    private static func makeParagraphStyle(
        tabInterval: CGFloat, baseWritingDirection: CTWritingDirection?
    ) -> CTParagraphStyle {
        let stops = [] as CFArray
        let dir = baseWritingDirection ?? .natural
        return withUnsafePointer(to: stops) { stopsPtr in
            withUnsafePointer(to: tabInterval) { intervalPtr in
                withUnsafePointer(to: dir) { dirPtr in
                    var settings: [CTParagraphStyleSetting] = []
                    if tabInterval > 0 {
                        settings.append(
                            CTParagraphStyleSetting(
                                spec: .tabStops, valueSize: MemoryLayout<CFArray>.size, value: stopsPtr))
                        settings.append(
                            CTParagraphStyleSetting(
                                spec: .defaultTabInterval, valueSize: MemoryLayout<CGFloat>.size, value: intervalPtr))
                    }
                    if baseWritingDirection != nil {
                        settings.append(
                            CTParagraphStyleSetting(
                                spec: .baseWritingDirection, valueSize: MemoryLayout<CTWritingDirection>.size,
                                value: dirPtr))
                    }
                    return CTParagraphStyleCreate(settings, settings.count)
                }
            }
        }
    }
}
