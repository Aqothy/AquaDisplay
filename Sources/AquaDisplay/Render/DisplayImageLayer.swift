import AquaText
import CoreGraphics
import QuartzCore

/// An image and the size it was decoded for, which its source may have had too few pixels for.
final class SharedCGImage: Sendable {
    let cgImage: CGImage
    private let targetPixelSize: CGSize

    init(_ cgImage: CGImage, for request: DisplayImageRequest? = nil) {
        self.cgImage = cgImage
        targetPixelSize = request?.targetPixelSize ?? .zero
    }

    /// Whether decoding the same source for `other` wouldn't look better. A bitmap this close to the size asked for looks
    /// the same, so small resizes don't decode again.
    func covers(_ other: DisplayImageRequest) -> Bool {
        targetPixelSize.width >= other.targetPixelSize.width * 0.85
            && targetPixelSize.height >= other.targetPixelSize.height * 0.85
    }
}

final class DisplayImageLayer: CALayer {
    enum State: Equatable {
        case placeholder
        /// Shows an image the app handed over.
        case direct
        case loaded(DisplayImageAsset)
        case failed(DisplayImageAsset)
    }

    private(set) var state = State.placeholder
    private(set) var image: SharedCGImage?
    private(set) var slot: DisplayImageSlot?
    private var appearance: DisplayAppearance?
    /// How far the slot is above or below the view, negative in view.
    var distance: CGFloat = .infinity
    /// The load the slot waits for.
    @MainActor weak var load: DisplayImageLoad? {
        didSet {
            oldValue?.layers.removeAll { $0 === self }
            load?.layers.append(self)
        }
    }

    var isShowingImage: Bool {
        switch state {
        case .direct, .loaded: true
        case .placeholder, .failed: false
        }
    }

    override func action(forKey event: String) -> (any CAAction)? { nil }
}

@MainActor
extension DisplayImageLayer {
    func applyStyle(_ slot: DisplayImageSlot, appearance: DisplayAppearance, scale: CGFloat) {
        guard self.slot != slot || self.appearance !== appearance || contentsScale != scale else { return }
        self.slot = slot
        self.appearance = appearance
        frame = slot.frame
        zPosition = slot.isInText ? 1 : 0
        contentsScale = scale
        contentsGravity = slot.contentMode.contentsGravity
        cornerRadius = slot.cornerRadius
        cornerCurve = .continuous
        masksToBounds = slot.cornerRadius > 0 || slot.contentMode == .aspectFill
        borderWidth = slot.borderWidth
        borderColor = slot.borderColor.flatMap(appearance.colors.resolve)
        if #available(iOS 26.0, macOS 26.0, *) {
            preferredDynamicRange = slot.dynamicRange.caDynamicRange
        } else {
            wantsExtendedDynamicRangeContent = slot.dynamicRange != .standard
        }
        updateBackground()
    }

    func show(_ image: SharedCGImage?, as state: State, fades: Bool = false) {
        removeAnimation(forKey: kCATransition)
        if fades { add(CATransition(), forKey: kCATransition) }
        self.state = state
        if self.image !== image {
            self.image = image
            contents = image?.cgImage
        }
        updateBackground()
    }

    /// Lets the next placement load the image again.
    func forgetFailure() {
        if case .failed = state { show(image, as: .placeholder) }
    }

    func release() {
        load = nil
        slot = nil
        show(nil, as: .placeholder)
    }

    private func updateBackground() {
        guard let slot, let appearance else { return }
        // A color behind an image that hides it would cost a rounded one a second pass on the GPU.
        let isHidden =
            isShowingImage && slot.contentMode == .aspectFill
            && image.map { DisplayImageDecoder.isOpaqueImage($0.cgImage) } ?? false
        backgroundColor = isHidden ? nil : slot.placeholderColor.flatMap(appearance.colors.resolve)
        isOpaque = isHidden && slot.cornerRadius == 0
    }
}
