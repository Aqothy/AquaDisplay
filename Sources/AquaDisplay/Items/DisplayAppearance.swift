public import AquaText
public import CoreGraphics
import Foundation

#if os(macOS)
    public import AppKit
#else
    public import UIKit
#endif

// Reference type so placed layers and band jobs share one retain instead of copying colors.
/// Immutable appearance snapshot shared across layout preparation and background band rasterization.
///
/// `DisplayAppearance` carries resolved selection highlight colors, a `TextColorResolving`
/// palette, and an optional caller-defined `theme` payload. Bump ``themeVersion`` whenever a theme
/// change affects item geometry (such as font sizes or padding) so ``DisplayController`` invalidates
/// cached prepared items and re-measures affected rows. Color-only changes (such as switching
/// between Light and Dark Mode) keep the same ``themeVersion`` and re-rasterize visible bands
/// without re-running layout.
public final class DisplayAppearance: @unchecked Sendable {
    public let isDark: Bool
    public let selectionColor: CGColor
    public let inactiveSelectionColor: CGColor
    /// Palette used to resolve semantic and dynamic `TextColor` values during rasterization.
    public let colors: any TextColorResolving
    /// Optional caller-defined theme forwarded to items through ``DisplayContext/theme(as:)``.
    public let theme: (any Sendable)?
    /// Monotonic version counter for layout-affecting theme settings.
    ///
    /// Changing this invalidates prepared item caches and remembered sizes in ``DisplayController``.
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

    /// Returns a copy of this appearance with any non-`nil` arguments replaced.
    ///
    /// Use this inside ``DisplayController/appearanceProvider`` to layer custom color tokens or a
    /// theme onto the platform-resolved system appearance.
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

    /// A copy with `theme` replaced, `nil` included (``with(colors:theme:themeVersion:)`` treats
    /// `nil` as "keep").
    func replacingTheme(_ theme: (any Sendable)?, version: Int) -> DisplayAppearance {
        DisplayAppearance(
            isDark: isDark, selectionColor: selectionColor,
            inactiveSelectionColor: inactiveSelectionColor, colors: colors, theme: theme,
            themeVersion: version)
    }

    /// Default Light Mode appearance used before a platform host resolves system colors.
    public static let fallback = DisplayAppearance(
        isDark: false,
        selectionColor: CGColor(srgbRed: 0.7, green: 0.84, blue: 1, alpha: 1),
        inactiveSelectionColor: CGColor(gray: 0.86, alpha: 1),
        colors: TextColorMap.lightFallback
    )
}

extension DisplayAppearance {
    #if os(macOS)
        /// Resolves standard macOS label and selection colors for `appearance`.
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
        /// Resolves standard iOS label and selection colors for `traits`.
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

/// Read-only rendering and theming context passed to items during estimation, preparation,
/// drawing, selection, and accessibility queries.
public struct DisplayContext: Sendable {
    public let appearance: DisplayAppearance

    public init(appearance: DisplayAppearance = .fallback) {
        self.appearance = appearance
    }

    public var isDark: Bool { appearance.isDark }
    public var colors: any TextColorResolving { appearance.colors }
    public var themeVersion: Int { appearance.themeVersion }

    /// Returns ``DisplayAppearance/theme`` cast to `type`, or `nil` if unset or a different type.
    public func theme<T>(as type: T.Type = T.self) -> T? {
        appearance.theme as? T
    }
}
