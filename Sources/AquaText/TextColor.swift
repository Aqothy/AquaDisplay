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

public enum TextColor: Hashable, Sendable {
    case token(TextColorToken)
    case rgba(red: Float, green: Float, blue: Float, alpha: Float)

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
    private let custom: [TextColorToken: CGColor]

    public init(
        primary: CGColor,
        secondary: CGColor,
        tertiary: CGColor,
        custom: [TextColorToken: CGColor] = [:]
    ) {
        self.primary = primary
        self.secondary = secondary
        self.tertiary = tertiary
        self.custom = custom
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
        }
    }

    public static let lightFallback = TextColorMap(
        primary: CGColor(gray: 0, alpha: 0.85),
        secondary: CGColor(gray: 0, alpha: 0.5),
        tertiary: CGColor(gray: 0, alpha: 0.26)
    )

    public static let darkFallback = TextColorMap(
        primary: CGColor(gray: 1, alpha: 0.9),
        secondary: CGColor(gray: 1, alpha: 0.55),
        tertiary: CGColor(gray: 1, alpha: 0.3)
    )
}
