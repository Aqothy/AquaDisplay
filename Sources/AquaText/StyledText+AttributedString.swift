import CoreGraphics
import CoreText
public import Foundation

#if canImport(AppKit)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

extension StyledText {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private static let extendedSRGBColorSpace = CGColorSpace(name: CGColorSpace.extendedSRGB)
    private static let ctFontKey = NSAttributedString.Key(kCTFontAttributeName as String)
    private static let ctForegroundColorKey = NSAttributedString.Key(
        kCTForegroundColorAttributeName as String)
    private static let nsForegroundColorKey = NSAttributedString.Key("NSColor")
    private static let nsBackgroundColorKey = NSAttributedString.Key("NSBackgroundColor")
    private static let underlineStyleKey = NSAttributedString.Key(
        kCTUnderlineStyleAttributeName as String)
    private static let strikethroughStyleKey = NSAttributedString.Key("NSStrikethrough")
    private static let linkKey = NSAttributedString.Key("NSLink")
    private static let paragraphStyleKey = NSAttributedString.Key(
        kCTParagraphStyleAttributeName as String)
    private static let ctTrackingKey = NSAttributedString.Key(kCTTrackingAttributeName as String)
    private static let ctKernKey = NSAttributedString.Key(kCTKernAttributeName as String)
    private static let ctBaselineOffsetKey = NSAttributedString.Key(
        kCTBaselineOffsetAttributeName as String)
    private static let nsBaselineOffsetKey = NSAttributedString.Key("NSBaselineOffset")
    private static let inlinePresentationIntentKey = NSAttributedString.Key(
        "NSInlinePresentationIntent")

    private struct BridgedParagraphInfo {
        var firstLineIndent: CGFloat = 0
        var headIndent: CGFloat = 0
        var spacingBefore: CGFloat = 0
        var spacingAfter: CGFloat = 0
        var alignment: TextAlignment = .natural
        var tabInterval: CGFloat = 0
    }

    /// Converts an `NSAttributedString` into a ``StyledText``.
    ///
    /// Safe to call off the main thread. Dynamic `NSColor` and `UIColor` values are resolved for
    /// both Light and Dark appearances into ``TextColor/dynamic(light:dark:)`` so the resulting
    /// text adapts automatically when appearance changes.
    ///
    /// Maps fonts (`NSFont`, `UIFont`, `CTFont`), Foundation `InlinePresentationIntent` (bold,
    /// italic, code, strikethrough), foreground and background colors, single underline and
    /// strikethrough, links (`URL` or `String`), tracking and kern, baseline offset, and
    /// `NSParagraphStyle` or `CTParagraphStyle` alignment, indents, spacing, and tab interval.
    /// Inline attachments (`NSTextAttachment`), strokes, shadows, line heights and spacing, tail indents, and tab
    /// stops are ignored.
    ///
    /// - Parameters:
    ///   - attributedString: The source attributed string to convert.
    ///   - defaultFont: Font used for runs that omit a font attribute.
    ///   - defaultColor: Foreground color used for runs that omit a foreground color attribute.
    public init(
        attributedString: NSAttributedString,
        defaultFont: TextFont,
        defaultColor: TextColor = .primary
    ) {
        self.init()
        let totalLength = attributedString.length
        guard totalLength > 0 else { return }

        let nsString = attributedString.string as NSString
        var colorCache: [ObjectIdentifier: (object: AnyObject, color: TextColor?)] = [:]
        func cachedColor(_ value: Any?) -> TextColor? {
            guard let value else { return nil }
            let obj = value as AnyObject
            let id = ObjectIdentifier(obj)
            if let hit = colorCache[id] { return hit.color }
            let resolved = Self.extractColor(value)
            colorCache[id] = (obj, resolved)
            return resolved
        }
        var runCursor = 0
        var sawParagraphStyle = false
        attributedString.enumerateAttributes(
            in: NSRange(location: 0, length: totalLength), options: []
        ) { attrs, range, _ in
            let lo = max(range.location, runCursor)
            var hi = NSMaxRange(range)
            // Keep UTF-16 surrogate pairs in one run so substring bridging never splits a scalar.
            if hi < totalLength, hi > lo,
                UTF16.isLeadSurrogate(nsString.character(at: hi - 1)),
                UTF16.isTrailSurrogate(nsString.character(at: hi))
            {
                hi += 1
            }
            guard hi > lo else { return }
            runCursor = hi
            let adjusted = NSRange(location: lo, length: hi - lo)
            var font = Self.extractFont(attrs[Self.ctFontKey], fallback: defaultFont)
            var isStruck = Self.nonZeroInt(attrs[Self.strikethroughStyleKey])
            if let rawIntent = (attrs[Self.inlinePresentationIntentKey] as? NSNumber)?.uintValue {
                let intent = InlinePresentationIntent(rawValue: rawIntent)
                let bold = intent.contains(.stronglyEmphasized)
                let italic = intent.contains(.emphasized)
                font = intent.contains(.code) ? font.forCode(bold: bold, italic: italic) : font.with(bold: bold, italic: italic)
                if intent.contains(.strikethrough) { isStruck = true }
            }

            let foreground =
                cachedColor(attrs[Self.ctForegroundColorKey])
                ?? cachedColor(attrs[Self.nsForegroundColorKey])
                ?? defaultColor

            let isUnderlined = Self.nonZeroInt(attrs[Self.underlineStyleKey])
            let linkIndex = Self.extractURL(attrs[Self.linkKey]).map { self.link($0) }
            let tracking =
                Self.nonZeroCGFloat(attrs[Self.ctTrackingKey])
                ?? Self.nonZeroCGFloat(attrs[Self.ctKernKey])
                ?? 0
            let baselineOffset =
                Self.nonZeroCGFloat(attrs[Self.ctBaselineOffsetKey])
                ?? Self.nonZeroCGFloat(attrs[Self.nsBaselineOffsetKey])
                ?? 0
            let rawParaStyle = attrs[Self.paragraphStyleKey]
            if rawParaStyle != nil { sawParagraphStyle = true }
            let tabInterval = Self.extractParagraphInfo(rawParaStyle).tabInterval

            var style = TextRunStyle(
                color: foreground, isUnderlined: isUnderlined, isStruck: isStruck, linkIndex: linkIndex,
                tracking: tracking, baselineOffset: baselineOffset)
            // An attributed background fills its run exactly, as text views draw it.
            if let background = cachedColor(attrs[Self.nsBackgroundColorKey]), background != .clear {
                style.backgroundColor = background
                style.backgroundCornerRadius = 0
                style.backgroundInsets = .zero
            }
            append(
                nsString.substring(with: adjusted), font: font, style: style, tabInterval: tabInterval)
        }

        guard sawParagraphStyle else { return }
        var parsedParagraphs: [StyledParagraph] = []
        var hasCustomParagraph = false
        var prevSpacingAfter: CGFloat = 0
        var cursor = 0
        while cursor < totalLength {
            let pStart = cursor
            let info = Self.extractParagraphInfo(
                attributedString.attribute(Self.paragraphStyleKey, at: pStart, effectiveRange: nil))
            let spacingBefore =
                pStart > 0 ? prevSpacingAfter + info.spacingBefore : info.spacingBefore
            let para = StyledParagraph(
                start: pStart,
                firstLineIndent: info.firstLineIndent,
                headIndent: info.headIndent,
                spacingBefore: spacingBefore,
                alignment: info.alignment)
            if para.firstLineIndent != 0 || para.headIndent != 0 || para.spacingBefore != 0
                || para.alignment != .natural
            {
                hasCustomParagraph = true
            }
            parsedParagraphs.append(para)
            prevSpacingAfter = info.spacingAfter

            var paraEnd = 0
            nsString.getParagraphStart(
                nil, end: &paraEnd, contentsEnd: nil, for: NSRange(location: cursor, length: 0))
            cursor = paraEnd
        }
        if hasCustomParagraph { paragraphs = parsedParagraphs }
    }

    /// Converts a Swift Foundation `AttributedString` (including Markdown attributed strings) into
    /// a ``StyledText``.
    ///
    /// Safe to call off the main thread. Bridges through `NSAttributedString` and maps the same
    /// standard attributes as the `NSAttributedString` initializer.
    ///
    /// - Parameters:
    ///   - attributedString: The source Swift `AttributedString`.
    ///   - defaultFont: Font used for runs that omit a font attribute.
    ///   - defaultColor: Foreground color used for runs that omit a foreground color attribute.
    public init(
        attributedString: AttributedString,
        defaultFont: TextFont,
        defaultColor: TextColor = .primary
    ) {
        self.init(
            attributedString: NSAttributedString(attributedString),
            defaultFont: defaultFont,
            defaultColor: defaultColor)
    }

    private static func nonZeroInt(_ value: Any?) -> Bool {
        ((value as? NSNumber)?.intValue ?? 0) != 0
    }

    private static func nonZeroCGFloat(_ value: Any?) -> CGFloat? {
        guard let number = value as? NSNumber else { return nil }
        let v = CGFloat(number.doubleValue)
        return v.isFinite && v != 0 ? v : nil
    }

    private static func extractURL(_ value: Any?) -> URL? {
        if let url = value as? URL { return url }
        if let string = value as? String { return URL(string: string) }
        return nil
    }

    private static func extractFont(_ value: Any?, fallback: TextFont) -> TextFont {
        guard let value else { return fallback }
        #if canImport(AppKit)
            if let nsFont = value as? NSFont { return TextFont(font: nsFont as CTFont) }
        #elseif canImport(UIKit)
            if let uiFont = value as? UIFont { return TextFont(font: uiFont as CTFont) }
        #endif
        let obj = value as AnyObject
        if CFGetTypeID(obj) == CTFontGetTypeID() {
            return TextFont(font: unsafeDowncast(obj, to: CTFont.self))
        }
        return fallback
    }

    #if canImport(AppKit)
        private nonisolated(unsafe) static let lightAppearance = NSAppearance(named: .aqua)
        private nonisolated(unsafe) static let darkAppearance = NSAppearance(named: .darkAqua)
    #endif

    private static func extractColor(_ value: Any?) -> TextColor? {
        guard let value else { return nil }
        #if canImport(AppKit)
            if let nsColor = value as? NSColor {
                var lightCG: CGColor?
                var darkCG: CGColor?
                lightAppearance?.performAsCurrentDrawingAppearance { lightCG = nsColor.cgColor }
                darkAppearance?.performAsCurrentDrawingAppearance { darkCG = nsColor.cgColor }
                guard let light = extractRGBA(lightCG ?? nsColor.cgColor),
                    let dark = extractRGBA(darkCG ?? nsColor.cgColor)
                else { return nil }
                return makeTextColor(light: light, dark: dark)
            }
        #elseif canImport(UIKit)
            if let uiColor = value as? UIColor {
                let lightCG = uiColor.resolvedColor(
                    with: UITraitCollection(userInterfaceStyle: .light)
                ).cgColor
                let darkCG = uiColor.resolvedColor(
                    with: UITraitCollection(userInterfaceStyle: .dark)
                ).cgColor
                guard let light = extractRGBA(lightCG), let dark = extractRGBA(darkCG) else {
                    return nil
                }
                return makeTextColor(light: light, dark: dark)
            }
        #endif
        let obj = value as AnyObject
        guard CFGetTypeID(obj) == CGColor.typeID else { return nil }
        let cgColor = unsafeDowncast(obj, to: CGColor.self)
        guard let rgba = extractRGBA(cgColor) else { return nil }
        return makeTextColor(light: rgba, dark: rgba)
    }

    private static func extractRGBA(_ cgColor: CGColor) -> TextRGBA? {
        // sRGB would cut off what only a wider space has.
        let space = cgColor.colorSpace?.isWideGamutRGB == true ? extendedSRGBColorSpace : sRGBColorSpace
        let srgb = space.flatMap { cgColor.converted(to: $0, intent: .defaultIntent, options: nil) } ?? cgColor
        guard let components = srgb.components, !components.isEmpty else { return nil }
        let alpha = Float(srgb.alpha)
        if components.count >= 3 {
            return TextRGBA(
                red: Float(components[0]), green: Float(components[1]),
                blue: Float(components[2]), alpha: alpha)
        }
        let gray = Float(components[0])
        return TextRGBA(red: gray, green: gray, blue: gray, alpha: alpha)
    }

    private static func makeTextColor(light: TextRGBA, dark: TextRGBA) -> TextColor {
        if light == dark {
            return light.alpha <= 0
                ? .clear
                : .rgba(red: light.red, green: light.green, blue: light.blue, alpha: light.alpha)
        }
        return .dynamic(light: light, dark: dark)
    }

    private static func extractParagraphInfo(_ value: Any?) -> BridgedParagraphInfo {
        guard let value else { return BridgedParagraphInfo() }
        #if canImport(AppKit) || canImport(UIKit)
            if let nsStyle = value as? NSParagraphStyle {
                return BridgedParagraphInfo(
                    firstLineIndent: max(0, nsStyle.firstLineHeadIndent),
                    headIndent: max(0, nsStyle.headIndent),
                    spacingBefore: max(0, nsStyle.paragraphSpacingBefore),
                    spacingAfter: max(0, nsStyle.paragraphSpacing),
                    alignment: mapNSTextAlignment(nsStyle.alignment),
                    tabInterval: max(0, nsStyle.defaultTabInterval))
            }
        #endif
        let obj = value as AnyObject
        guard CFGetTypeID(obj) == CTParagraphStyleGetTypeID() else {
            return BridgedParagraphInfo()
        }
        let ctStyle = unsafeDowncast(obj, to: CTParagraphStyle.self)
        func cgFloat(_ spec: CTParagraphStyleSpecifier) -> CGFloat {
            var value: CGFloat = 0
            return CTParagraphStyleGetValueForSpecifier(
                ctStyle, spec, MemoryLayout<CGFloat>.size, &value) ? max(0, value) : 0
        }
        var alignment = CTTextAlignment.natural
        let hasAlignment = CTParagraphStyleGetValueForSpecifier(
            ctStyle, .alignment, MemoryLayout<CTTextAlignment>.size, &alignment)
        return BridgedParagraphInfo(
            firstLineIndent: cgFloat(.firstLineHeadIndent),
            headIndent: cgFloat(.headIndent),
            spacingBefore: cgFloat(.paragraphSpacingBefore),
            spacingAfter: cgFloat(.paragraphSpacing),
            alignment: hasAlignment ? mapCTTextAlignment(alignment) : .natural,
            tabInterval: cgFloat(.defaultTabInterval))
    }

    #if canImport(AppKit) || canImport(UIKit)
        private static func mapNSTextAlignment(_ alignment: NSTextAlignment) -> TextAlignment {
            switch alignment {
            case .natural: .natural
            case .left: .leading
            case .center: .center
            case .right: .trailing
            case .justified: .justified
            @unknown default: .natural
            }
        }
    #endif

    private static func mapCTTextAlignment(_ alignment: CTTextAlignment) -> TextAlignment {
        switch alignment {
        case .natural: .natural
        case .left: .leading
        case .center: .center
        case .right: .trailing
        case .justified: .justified
        @unknown default: .natural
        }
    }
}
