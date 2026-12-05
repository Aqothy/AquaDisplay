import CoreGraphics
import Foundation

public struct TextColorToken: RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let primary = TextColorToken(rawValue: 0)
    public static let secondary = TextColorToken(rawValue: 1)
    public static let tertiary = TextColorToken(rawValue: 2)
    public static let clear = TextColorToken(rawValue: 3)
}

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

    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue),
            alpha: CGFloat(alpha))
    }

    public var resolvedCGColor: CGColor? {
        alpha <= 0 ? nil : cgColor
    }
}

public enum TextColor: Hashable, Sendable {
    case token(TextColorToken)
    case rgba(red: Float, green: Float, blue: Float, alpha: Float)
    case dynamic(light: TextRGBA, dark: TextRGBA)

    public static let primary: TextColor = .token(.primary)
    public static let secondary: TextColor = .token(.secondary)
    public static let tertiary: TextColor = .token(.tertiary)
    public static let clear: TextColor = .token(.clear)
}

public protocol TextColorResolving: Sendable {
    func resolve(_ color: TextColor) -> CGColor?
}

// Reference type so placed layers and band jobs share one retain instead of copying every CGColor.
public final class TextColorMap: TextColorResolving, @unchecked Sendable {
    public let primary: CGColor
    public let secondary: CGColor
    public let tertiary: CGColor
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
            CGColor(
                srgbRed: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue),
                alpha: CGFloat(alpha))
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
