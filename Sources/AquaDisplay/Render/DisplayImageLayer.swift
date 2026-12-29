import AquaText
import CoreGraphics
import QuartzCore

/// A decoded image and what it was decoded for. A reference, so that slots can share it without keeping it.
final class SharedCGImage: @unchecked Sendable {
    // A bitmap this close to the size asked for looks the same, so small resizes don't decode again.
    private static let sufficientSize: CGFloat = 0.85

    let cgImage: CGImage
    /// What it was decoded for, as its source may have had fewer pixels to give than were asked for.
    private let requests: [DisplayImageRequest]
    private let isFullResolution: Bool

    convenience init(_ cgImage: CGImage, for request: DisplayImageRequest? = nil, isFullResolution: Bool = false) {
        self.init(
            cgImage, for: request.map { [$0] } ?? [],
            isFullResolution: isFullResolution || request?.contentMode == .center)
    }

    private init(_ cgImage: CGImage, for requests: [DisplayImageRequest], isFullResolution: Bool) {
        self.cgImage = cgImage
        self.requests = requests
        self.isFullResolution = isFullResolution
    }

    /// Whether decoding the same source for `other` wouldn't look better.
    func covers(_ other: DisplayImageRequest) -> Bool {
        let width = other.targetPixelSize.width * Self.sufficientSize
        let height = other.targetPixelSize.height * Self.sufficientSize
        if isFullResolution { return true }
        if requests.contains(where: {
            $0.contentMode == other.contentMode && $0.targetPixelSize.width >= width && $0.targetPixelSize.height >= height
        }) {
            return true
        }
        let (isWide, isTall) = (CGFloat(cgImage.width) >= width, CGFloat(cgImage.height) >= height)
        return switch other.contentMode {
        case .aspectFill, .fill: isWide && isTall
        case .aspectFit: isWide || isTall
        case .center: false
        }
    }

    /// Of two images decoded from one source the one with more pixels, which is good for what either was decoded for.
    func merged(with newer: SharedCGImage) -> SharedCGImage {
        let hasMorePixels = cgImage.width * cgImage.height > newer.cgImage.width * newer.cgImage.height
        let (best, other) = !newer.isFullResolution && (isFullResolution || hasMorePixels) ? (self, newer) : (newer, self)
        return SharedCGImage(
            best.cgImage, for: best.requests + other.requests.filter { !best.covers($0) },
            isFullResolution: best.isFullResolution)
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

    private static let fadeAnimationKey = "aquaImageFade"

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
        contentsRect = slot.contentsRect
        cornerRadius = slot.cornerRadius
        cornerCurve = slot.cornerCurve.caCornerCurve
        maskedCorners = slot.maskedCorners.caCornerMask
        masksToBounds = slot.cornerRadius > 0 || slot.contentMode == .aspectFill || slot.contentMode == .center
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
        if fades, let slot, slot.fadeDuration > 0 {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = slot.fadeDuration
            add(transition, forKey: Self.fadeAnimationKey)
        } else {
            removeAnimation(forKey: Self.fadeAnimationKey)
        }
        self.state = state
        if self.image !== image {
            if let old = self.image { Self.retire(old) }
            self.image = image
            contents = image?.cgImage
        }
        updateBackground()
    }

    /// Lets the next placement load the image again.
    func forgetFailure() {
        if case .failed = state { show(image, as: .placeholder) }
    }

    func resetForReuse() {
        load = nil
        slot = nil
        show(nil, as: .placeholder)
    }

    private func updateBackground() {
        guard let slot, let appearance else { return }
        // A color behind an image that hides it would cost a rounded one a second pass on the GPU.
        let isHidden =
            isShowingImage && (slot.contentMode == .aspectFill || slot.contentMode == .fill)
            && (slot.isOpaque || image.map { DisplayImageDecoder.isOpaqueImage($0.cgImage) } ?? false)
        var color = slot.placeholderColor
        if case .failed = state { color = slot.failureColor ?? color }
        backgroundColor = isHidden ? nil : color.flatMap(appearance.colors.resolve)
        isOpaque = isHidden && slot.cornerRadius == 0
    }

    // Batch retired CGImages on MainActor and release them off-main on the next runloop turn,
    // after CA::Transaction::commit() drops its own reference, preventing main-thread VM stalls.
    private static var retiredImages: [SharedCGImage] = []

    private static func retire(_ image: SharedCGImage) {
        retiredImages.append(image)
        guard retiredImages.count == 1 else { return }
        Task { discardRetiredImages() }
    }

    static func discardRetiredImages() {
        releaseOffMain(exchange(&retiredImages, with: []))
    }
}
