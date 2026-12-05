public import AquaText
import CoreGraphics
import Foundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

// Reference type so placed layers and band jobs share one retain instead of copying colors.
public final class DisplayAppearance: @unchecked Sendable {
    public let isDark: Bool
    public let selectionColor: CGColor
    public let inactiveSelectionColor: CGColor
    public let colors: any TextColorResolving
    public let theme: (any Sendable)?
    public let themeVersion: Int

    public init(
        isDark: Bool,
        selectionColor: CGColor,
        inactiveSelectionColor: CGColor,
        colors: any TextColorResolving,
        theme: (any Sendable)? = nil,
        themeVersion: Int = 0
    ) {
        self.isDark = isDark
        self.selectionColor = selectionColor
        self.inactiveSelectionColor = inactiveSelectionColor
        self.colors = colors
        self.theme = theme
        self.themeVersion = themeVersion
    }

    public func with(
        colors: (any TextColorResolving)? = nil,
        theme: (any Sendable)? = nil,
        themeVersion: Int? = nil
    ) -> DisplayAppearance {
        DisplayAppearance(
            isDark: isDark,
            selectionColor: selectionColor,
            inactiveSelectionColor: inactiveSelectionColor,
            colors: colors ?? self.colors,
            theme: theme ?? self.theme,
            themeVersion: themeVersion ?? self.themeVersion
        )
    }

    public static let fallback = DisplayAppearance(
        isDark: false,
        selectionColor: CGColor(srgbRed: 0.7, green: 0.84, blue: 1, alpha: 1),
        inactiveSelectionColor: CGColor(gray: 0.86, alpha: 1),
        colors: TextColorMap.lightFallback
    )
}

extension DisplayAppearance {
    #if os(macOS)
        @MainActor public static func system(
            for appearance: NSAppearance,
            theme: (any Sendable)? = nil,
            themeVersion: Int = 0
        ) -> DisplayAppearance {
            var resolved: DisplayAppearance?
            appearance.performAsCurrentDrawingAppearance {
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let colors = TextColorMap(
                    primary: NSColor.labelColor.cgColor,
                    secondary: NSColor.secondaryLabelColor.cgColor,
                    tertiary: NSColor.tertiaryLabelColor.cgColor,
                    isDark: isDark
                )
                resolved = DisplayAppearance(
                    isDark: isDark,
                    selectionColor: NSColor.selectedTextBackgroundColor.cgColor,
                    inactiveSelectionColor: NSColor.unemphasizedSelectedTextBackgroundColor.cgColor,
                    colors: colors,
                    theme: theme,
                    themeVersion: themeVersion
                )
            }
            return resolved
                ?? DisplayAppearance.fallback.with(theme: theme, themeVersion: themeVersion)
        }
    #else
        @MainActor public static func system(
            for traits: UITraitCollection,
            theme: (any Sendable)? = nil,
            themeVersion: Int = 0
        ) -> DisplayAppearance {
            func cg(_ color: UIColor) -> CGColor { color.resolvedColor(with: traits).cgColor }
            let isDark = traits.userInterfaceStyle == .dark
            let colors = TextColorMap(
                primary: cg(.label),
                secondary: cg(.secondaryLabel),
                tertiary: cg(.tertiaryLabel),
                isDark: isDark
            )
            return DisplayAppearance(
                isDark: isDark,
                selectionColor: cg(UIColor.tintColor.withAlphaComponent(0.25)),
                inactiveSelectionColor: cg(UIColor.systemGray.withAlphaComponent(0.25)),
                colors: colors,
                theme: theme,
                themeVersion: themeVersion
            )
        }
    #endif
}

public struct DisplayContext: Sendable {
    public let appearance: DisplayAppearance

    public init(appearance: DisplayAppearance = .fallback) {
        self.appearance = appearance
    }

    public var isDark: Bool { appearance.isDark }
    public var colors: any TextColorResolving { appearance.colors }
    public var themeVersion: Int { appearance.themeVersion }

    public func theme<T>(as type: T.Type = T.self) -> T? {
        appearance.theme as? T
    }
}
