import CoreGraphics
import Foundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

// Reference type so placed layers and band jobs share one retain instead of copying every CGColor.
public final class TextPalette: @unchecked Sendable {
    public let primary: CGColor
    public let secondary: CGColor
    public let tertiary: CGColor
    public let separator: CGColor
    public let inlineCodeBackground: CGColor
    public let surfaceBackground: CGColor
    public let surfaceBorder: CGColor
    public let accentSurface: CGColor
    public let warning: CGColor
    public let error: CGColor
    public let selection: CGColor
    public let inactiveSelection: CGColor
    public let isDark: Bool

    public init(
        primary: CGColor,
        secondary: CGColor,
        tertiary: CGColor,
        separator: CGColor,
        inlineCodeBackground: CGColor,
        surfaceBackground: CGColor,
        surfaceBorder: CGColor,
        accentSurface: CGColor,
        warning: CGColor,
        error: CGColor,
        selection: CGColor,
        inactiveSelection: CGColor,
        isDark: Bool
    ) {
        self.primary = primary
        self.secondary = secondary
        self.tertiary = tertiary
        self.separator = separator
        self.inlineCodeBackground = inlineCodeBackground
        self.surfaceBackground = surfaceBackground
        self.surfaceBorder = surfaceBorder
        self.accentSurface = accentSurface
        self.warning = warning
        self.error = error
        self.selection = selection
        self.inactiveSelection = inactiveSelection
        self.isDark = isDark
    }

    public func color(_ color: TextColor) -> CGColor? {
        switch color {
        case .primary: primary
        case .secondary: secondary
        case .tertiary: tertiary
        case .clear: nil
        case .rgba(let red, let green, let blue, let alpha):
            CGColor(
                srgbRed: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue),
                alpha: CGFloat(alpha))
        }
    }
}

extension TextPalette {
    #if os(macOS)
        @MainActor public static func resolve(for appearance: NSAppearance) -> TextPalette {
            var palette: TextPalette?
            appearance.performAsCurrentDrawingAppearance {
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                palette = TextPalette(
                    primary: NSColor.labelColor.cgColor,
                    secondary: NSColor.secondaryLabelColor.cgColor,
                    tertiary: NSColor.tertiaryLabelColor.cgColor,
                    separator: NSColor.separatorColor.cgColor,
                    inlineCodeBackground: NSColor.labelColor.withAlphaComponent(0.07).cgColor,
                    surfaceBackground: NSColor.labelColor.withAlphaComponent(isDark ? 0.11 : 0.055)
                        .cgColor,
                    surfaceBorder: NSColor.labelColor.withAlphaComponent(0.08).cgColor,
                    accentSurface: NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor,
                    warning: NSColor.systemOrange.withAlphaComponent(0.12).cgColor,
                    error: NSColor.systemRed.withAlphaComponent(0.12).cgColor,
                    selection: NSColor.selectedTextBackgroundColor.cgColor,
                    inactiveSelection: NSColor.unemphasizedSelectedTextBackgroundColor.cgColor,
                    isDark: isDark)
            }
            return palette ?? .fallback
        }
    #else
        @MainActor public static func resolve(for traits: UITraitCollection) -> TextPalette {
            func cg(_ color: UIColor) -> CGColor { color.resolvedColor(with: traits).cgColor }
            let isDark = traits.userInterfaceStyle == .dark
            return TextPalette(
                primary: cg(.label),
                secondary: cg(.secondaryLabel),
                tertiary: cg(.tertiaryLabel),
                separator: cg(.separator),
                inlineCodeBackground: cg(UIColor.label.withAlphaComponent(0.07)),
                surfaceBackground: cg(UIColor.label.withAlphaComponent(isDark ? 0.11 : 0.055)),
                surfaceBorder: cg(UIColor.label.withAlphaComponent(0.08)),
                accentSurface: cg(UIColor.tintColor.withAlphaComponent(0.15)),
                warning: cg(UIColor.systemOrange.withAlphaComponent(0.12)),
                error: cg(UIColor.systemRed.withAlphaComponent(0.12)),
                selection: cg(UIColor.tintColor.withAlphaComponent(0.25)),
                inactiveSelection: cg(UIColor.systemGray.withAlphaComponent(0.25)),
                isDark: isDark)
        }
    #endif

    public static let fallback = TextPalette(
        primary: CGColor(gray: 0, alpha: 0.85),
        secondary: CGColor(gray: 0, alpha: 0.5),
        tertiary: CGColor(gray: 0, alpha: 0.26),
        separator: CGColor(gray: 0, alpha: 0.1),
        inlineCodeBackground: CGColor(gray: 0, alpha: 0.07),
        surfaceBackground: CGColor(gray: 0, alpha: 0.055),
        surfaceBorder: CGColor(gray: 0, alpha: 0.08),
        accentSurface: CGColor(srgbRed: 0, green: 0.48, blue: 1, alpha: 0.15),
        warning: CGColor(srgbRed: 1, green: 0.58, blue: 0, alpha: 0.12),
        error: CGColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 0.12),
        selection: CGColor(srgbRed: 0.7, green: 0.84, blue: 1, alpha: 1),
        inactiveSelection: CGColor(gray: 0.86, alpha: 1),
        isDark: false)
}
