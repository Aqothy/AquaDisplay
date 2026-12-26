public import CoreGraphics
import Foundation

/// An identifier for a semantic color resolved at draw time.
///
/// Using tokens instead of concrete `CGColor` values keeps ``PreparedText`` and ``TextLayout``
/// independent of Light and Dark appearance changes. Raw values `0...3` are reserved for the
/// built-in tokens; define custom tokens at `4` or higher and map them in ``TextColorMap`` or a
/// custom ``TextColorResolving``.
public struct TextColorToken: RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let primary = TextColorToken(rawValue: 0)
    public static let secondary = TextColorToken(rawValue: 1)
    public static let tertiary = TextColorToken(rawValue: 2)
    /// Transparent token that skips drawing.
    public static let clear = TextColorToken(rawValue: 3)
}

/// An sRGB color stored as four 32-bit floating-point channels. Those of a color outside sRGB, as in Display P3,
/// go beyond `0...1`.
public struct TextRGBA: Hashable, Sendable {
    public var red: Float
    public var green: Float
    public var blue: Float
    public var alpha: Float

    public init(red: Float, green: Float, blue: Float, alpha: Float) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    private static let extendedSRGB = CGColorSpace(name: CGColorSpace.extendedSRGB)

    public var cgColor: CGColor {
        let (red, green, blue, alpha) = (CGFloat(red), CGFloat(green), CGFloat(blue), CGFloat(alpha))
        if min(red, green, blue) < 0 || max(red, green, blue) > 1, let space = Self.extendedSRGB,
            let color = CGColor(colorSpace: space, components: [red, green, blue, alpha])
        {
            return color
        }
        return CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    /// Returns ``cgColor`` when ``alpha`` is greater than zero, or `nil` when fully transparent.
    public var resolvedCGColor: CGColor? {
        alpha <= 0 ? nil : cgColor
    }
}

/// A deferred color specification resolved to a `CGColor` at draw time.
public enum TextColor: Hashable, Sendable {
    /// Semantic color looked up from a ``TextColorResolving`` palette at draw time.
    case token(TextColorToken)
    /// Fixed sRGB color independent of Light or Dark mode.
    case rgba(red: Float, green: Float, blue: Float, alpha: Float)
    /// Appearance-adaptive sRGB color pair selected by the active palette's dark-mode state.
    indirect case dynamic(light: TextRGBA, dark: TextRGBA)

    public static let primary: TextColor = .token(.primary)
    public static let secondary: TextColor = .token(.secondary)
    public static let tertiary: TextColor = .token(.tertiary)
    public static let clear: TextColor = .token(.clear)
}

/// Resolves semantic and dynamic ``TextColor`` values to concrete `CGColor` values at draw time.
///
/// Implementations must be thread-safe because ``TextRenderer`` invokes ``resolve(_:)`` on
/// background raster queues.
public protocol TextColorResolving: Sendable {
    /// Returns the concrete `CGColor` for `color`, or `nil` when drawing should be skipped.
    func resolve(_ color: TextColor) -> CGColor?
}

// Reference type so placed layers and band jobs share one retain instead of copying every CGColor.
/// A concrete ``TextColorResolving`` palette mapping standard and custom tokens to `CGColor` values.
public final class TextColorMap: TextColorResolving, @unchecked Sendable {
    public let primary: CGColor
    public let secondary: CGColor
    public let tertiary: CGColor
    /// Selects the dark variant when resolving ``TextColor/dynamic(light:dark:)``.
    public let isDark: Bool
    private let custom: [TextColorToken: CGColor]

    public init(
        primary: CGColor,
        secondary: CGColor,
        tertiary: CGColor,
        custom: [TextColorToken: CGColor] = [:],
        isDark: Bool = false
    ) {
        self.primary = primary
        self.secondary = secondary
        self.tertiary = tertiary
        self.custom = custom
        self.isDark = isDark
    }

    public func resolve(_ color: TextColor) -> CGColor? {
        switch color {
        case .token(let token):
            switch token {
            case .primary: primary
            case .secondary: secondary
            case .tertiary: tertiary
            case .clear: nil
            default: custom[token]
            }
        case .rgba(let red, let green, let blue, let alpha):
            TextRGBA(red: red, green: green, blue: blue, alpha: alpha).cgColor
        case .dynamic(let light, let dark):
            (isDark ? dark : light).resolvedCGColor
        }
    }

    public static let lightFallback = TextColorMap(
        primary: CGColor(gray: 0, alpha: 0.85),
        secondary: CGColor(gray: 0, alpha: 0.5),
        tertiary: CGColor(gray: 0, alpha: 0.26),
        isDark: false
    )

    public static let darkFallback = TextColorMap(
        primary: CGColor(gray: 1, alpha: 0.9),
        secondary: CGColor(gray: 1, alpha: 0.55),
        tertiary: CGColor(gray: 1, alpha: 0.3),
        isDark: true
    )
}
