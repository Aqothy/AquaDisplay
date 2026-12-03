import CoreGraphics
import Foundation

public struct DisplayViewport: Equatable, Sendable {
    public var size: CGSize
    public var topInset: CGFloat
    public var bottomInset: CGFloat

    public init(size: CGSize, topInset: CGFloat = 0, bottomInset: CGFloat = 0) {
        self.size = size
        self.topInset = topInset
        self.bottomInset = bottomInset
    }

    public var visibleHeight: CGFloat { max(0, size.height - topInset - bottomInset) }
}

@MainActor
public protocol DisplayViewportHost: AnyObject {
    var viewport: DisplayViewport? { get }
    var viewportTop: CGFloat { get }
    var scale: CGFloat { get }
    var colorSpace: CGColorSpace { get }
    func setDocumentHeight(_ height: CGFloat)
    func setViewportTop(_ top: CGFloat)
    func setContentVisible(_ visible: Bool)
    func setNeedsItemPlacement()
    func setNeedsFrameUpdates(_ needed: Bool)
    func setNeedsSelectionDisplay()
    func selectedTextWillChange()
    func selectedTextDidChange()
    var animatesJumps: Bool { get }
    func stopDeceleration()
}

extension DisplayViewportHost {
    public var colorSpace: CGColorSpace { DisplayRasterizer.defaultColorSpace }
    public func setNeedsSelectionDisplay() {}
    public func selectedTextWillChange() {}
    public func selectedTextDidChange() {}
    public var animatesJumps: Bool { false }
    public func stopDeceleration() {}
}

public struct ScrollBehavior: Equatable, Sendable {
    public enum AnchorEdge: Equatable, Sendable {
        case top
        case bottom
    }

    public var anchorEdge: AnchorEdge
    public var pinsToEnd: Bool

    public init(anchorEdge: AnchorEdge = .top, pinsToEnd: Bool = false) {
        self.anchorEdge = anchorEdge
        self.pinsToEnd = pinsToEnd
    }

    public static let `default` = ScrollBehavior()
    public static let bottomPinned = ScrollBehavior(anchorEdge: .bottom, pinsToEnd: true)
}

public struct ReadingPlace: Equatable, Sendable {
    public let anchorID: String
    public let offsetIntoItem: CGFloat
    public let groupID: String
    public let offsetIntoGroup: CGFloat
    // Copied slices (or empty when the anchor cannot be removed) so holding a ReadingPlace
    // never shares a layout's backing arrays and triggers COW during splices.
    public let idsAbove: [String]
    public let groupsAbove: [String]

    public init(
        anchorID: String,
        offsetIntoItem: CGFloat,
        groupID: String,
        offsetIntoGroup: CGFloat,
        idsAbove: [String] = [],
        groupsAbove: [String] = []
    ) {
        self.anchorID = anchorID
        self.offsetIntoItem = offsetIntoItem
        self.groupID = groupID
        self.offsetIntoGroup = offsetIntoGroup
        self.idsAbove = idsAbove
        self.groupsAbove = groupsAbove
    }
}

public struct DisplaySavedPlace: Equatable, Sendable {
    public let anchorID: String
    public let offsetIntoItem: CGFloat
    public let groupID: String
    public let offsetIntoGroup: CGFloat

    public init(
        anchorID: String, offsetIntoItem: CGFloat, groupID: String, offsetIntoGroup: CGFloat
    ) {
        self.anchorID = anchorID
        self.offsetIntoItem = offsetIntoItem
        self.groupID = groupID
        self.offsetIntoGroup = offsetIntoGroup
    }
}

public struct DisplayMeasuredSizes: Equatable, Sendable {
    public let width: CGFloat
    public let themeVersion: Int
    public var itemSizes: [String: CGSize]
    public var groupSizes: [String: CGSize]

    public init(
        width: CGFloat,
        themeVersion: Int,
        itemSizes: [String: CGSize],
        groupSizes: [String: CGSize] = [:]
    ) {
        self.width = width
        self.themeVersion = themeVersion
        self.itemSizes = itemSizes
        self.groupSizes = groupSizes
    }
}

public struct FollowState: Equatable, Sendable {
    public private(set) var isFollowing: Bool
    public private(set) var resumesWhenEndBecomesVisible: Bool

    public init(isFollowing: Bool = true) {
        self.isFollowing = isFollowing
        self.resumesWhenEndBecomesVisible = isFollowing
    }

    public mutating func note(_ scroll: ScrollFollowPolicy.ReaderScroll) {
        switch scroll {
        case .awayFromEnd:
            isFollowing = false
            resumesWhenEndBecomesVisible = false
        case .reachedEnd:
            isFollowing = true
            resumesWhenEndBecomesVisible = true
        }
    }

    public mutating func noteEndVisible(_ isVisible: Bool) {
        if isVisible, resumesWhenEndBecomesVisible { isFollowing = true }
    }

    public mutating func noteExpansion() {
        isFollowing = false
        resumesWhenEndBecomesVisible = true
    }

    public mutating func noteJumpToEnd() {
        isFollowing = true
        resumesWhenEndBecomesVisible = true
    }
}

public enum ScrollFollowPolicy {
    public static let minimumMovement: CGFloat = 0.5
    public static let nearEndDistance: CGFloat = 24

    public enum ReaderScroll: Equatable, Sendable {
        case awayFromEnd
        case reachedEnd
    }

    public static func readerScroll(
        from: CGFloat, to: CGFloat, endTop: CGFloat, isNearBottom: Bool
    ) -> ReaderScroll? {
        func clamped(_ top: CGFloat) -> CGFloat { min(max(top, 0), endTop) }
        let start = clamped(from)
        let stop = clamped(to)
        guard abs(stop - start) > minimumMovement else { return nil }
        return stop > start && isNearBottom ? .reachedEnd : .awayFromEnd
    }
}
