import AquaText
import CoreGraphics
import Foundation
import QuartzCore

/// A decoded image and what it was decoded for. A reference, so that slots can share it without keeping it.
final class SharedCGImage: @unchecked Sendable {
    // A bitmap this close to the size asked for looks the same, so small resizes don't decode again.
    static let sufficientSize: CGFloat = 0.85

    let cgImage: CGImage
    var isOpaque: Bool { DisplayImageDecoder.isOpaqueImage(cgImage) }
    var width: Int { cgImage.width }
    var height: Int { cgImage.height }
    private let request: DisplayImageRequest?
    private let isFullResolution: Bool

    init(_ cgImage: CGImage, for request: DisplayImageRequest? = nil, isFullResolution: Bool = false) {
        self.cgImage = cgImage
        self.request = request
        self.isFullResolution = isFullResolution || request?.contentMode == .center
    }

    /// Whether decoding the same source for `other` wouldn't look better.
    func covers(_ other: DisplayImageRequest) -> Bool {
        let width = other.targetPixelSize.width * Self.sufficientSize
        let height = other.targetPixelSize.height * Self.sufficientSize
        if isFullResolution { return true }
        // The source may have had fewer pixels to give than were asked for.
        if let request, request.contentMode == other.contentMode, request.targetPixelSize.width >= width,
            request.targetPixelSize.height >= height
        {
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
        guard !newer.isFullResolution, isFullResolution || hasMorePixels else { return newer }
        return SharedCGImage(cgImage, for: newer.request ?? request, isFullResolution: isFullResolution)
    }
}

final class DisplayImageLayer: CALayer {
    private static let fadeAnimationKey = "aquaImageFade"

    private enum DisplayState {
        case placeholder
        case direct
        case loaded(
            key: DisplayImageKey, dynamicRange: DisplayImageDynamicRange,
            satisfiedPixelSize: CGSize)
        case failed(key: DisplayImageKey, dynamicRange: DisplayImageDynamicRange)
    }

    private var currentImage: SharedCGImage?
    private var state: DisplayState = .placeholder
    private(set) var generation = 0
    private var appliedSlot: DisplayImageSlot?
    private var appliedAppearance: DisplayAppearance?
    private var appliedScale: CGFloat = 0

    override init() {
        super.init()
        needsDisplayOnBoundsChange = false
        isOpaque = false
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func action(forKey event: String) -> (any CAAction)? { nil }

    func bumpGeneration() {
        generation &+= 1
    }

    var currentCGImage: CGImage? { currentImage?.cgImage }

    var isShowingLoadedImage: Bool {
        switch state {
        case .loaded, .direct: true
        case .placeholder, .failed: false
        }
    }

    var isShowingDirectImage: Bool {
        if case .direct = state { return true }
        return false
    }

    var didFailLoad: Bool {
        if case .failed = state { return true }
        return false
    }

    func isLoaded(key: DisplayImageKey, dynamicRange: DisplayImageDynamicRange) -> Bool {
        if case .loaded(let loadedKey, let loadedRange, _) = state {
            return loadedKey == key && loadedRange == dynamicRange
        }
        return false
    }

    func matchesLoaded(
        key: DisplayImageKey, dynamicRange: DisplayImageDynamicRange,
        targetPixelSize: CGSize, contentMode: DisplayImageContentMode, isResizing: Bool
    ) -> Bool {
        guard case .loaded(let loadedKey, let loadedRange, let satisfiedSize) = state,
            loadedKey == key, loadedRange == dynamicRange
        else { return false }
        if isResizing { return true }
        let ratio = SharedCGImage.sufficientSize
        if satisfiedSize.width >= targetPixelSize.width * ratio
            && satisfiedSize.height >= targetPixelSize.height * ratio
        {
            return true
        }
        return currentImage?.covers(
            DisplayImageRequest(key: key, targetPixelSize: targetPixelSize, scale: 1, contentMode: contentMode)) == true
    }

    func matchesFailed(key: DisplayImageKey, dynamicRange: DisplayImageDynamicRange) -> Bool {
        if case .failed(let failedKey, let failedRange) = state {
            return failedKey == key && failedRange == dynamicRange
        }
        return false
    }

    @MainActor
    func applyStyle(
        _ slot: DisplayImageSlot, appearance: DisplayAppearance, scale: CGFloat,
        refreshBackground: Bool = false
    ) {
        let styleChanged =
            appliedSlot != slot || appliedAppearance !== appearance || appliedScale != scale
        if frame != slot.frame { frame = slot.frame }
        if styleChanged {
            appliedSlot = slot
            appliedAppearance = appearance
            appliedScale = scale
            contentsScale = scale
            contentsGravity = slot.contentMode.contentsGravity
            if contentsRect != slot.contentsRect { contentsRect = slot.contentsRect }
            cornerRadius = slot.cornerRadius
            cornerCurve = slot.cornerCurve.caCornerCurve
            maskedCorners = slot.maskedCorners.caCornerMask
            masksToBounds =
                slot.cornerRadius > 0 || slot.contentMode == .aspectFill
                || slot.contentMode == .center
            borderWidth = slot.borderWidth
            borderColor = slot.borderColor.flatMap { appearance.colors.resolve($0) }
            applyDynamicRange(slot.dynamicRange)
        }
        if styleChanged || refreshBackground {
            updateBackgroundAndOpacity(slot: slot, appearance: appearance)
        }
    }

    @MainActor
    func showDirectImage(
        _ shared: SharedCGImage, slot: DisplayImageSlot, appearance: DisplayAppearance,
        scale: CGFloat
    ) {
        removeAnimation(forKey: Self.fadeAnimationKey)
        generation &+= 1
        state = .direct
        replaceContents(with: shared)
        applyStyle(slot, appearance: appearance, scale: scale, refreshBackground: true)
    }

    @MainActor
    func showLoadedImage(
        _ shared: SharedCGImage,
        key: DisplayImageKey,
        dynamicRange: DisplayImageDynamicRange,
        requestedPixelSize: CGSize,
        slot: DisplayImageSlot,
        appearance: DisplayAppearance,
        scale: CGFloat,
        animateFade: Bool
    ) {
        if animateFade && slot.fadeDuration > 0 {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = slot.fadeDuration
            add(transition, forKey: Self.fadeAnimationKey)
        } else {
            removeAnimation(forKey: Self.fadeAnimationKey)
        }
        let satisfied = CGSize(
            width: max(CGFloat(shared.width), requestedPixelSize.width),
            height: max(CGFloat(shared.height), requestedPixelSize.height))
        state = .loaded(key: key, dynamicRange: dynamicRange, satisfiedPixelSize: satisfied)
        replaceContents(with: shared)
        applyStyle(slot, appearance: appearance, scale: scale, refreshBackground: true)
    }

    @MainActor
    func showProgressImage(
        _ shared: SharedCGImage, slot: DisplayImageSlot, appearance: DisplayAppearance,
        scale: CGFloat
    ) {
        guard !isShowingLoadedImage else { return }
        replaceContents(with: shared)
        applyStyle(slot, appearance: appearance, scale: scale, refreshBackground: true)
    }

    @MainActor
    func showPlaceholder(
        _ placeholder: SharedCGImage?, slot: DisplayImageSlot, appearance: DisplayAppearance,
        scale: CGFloat
    ) {
        removeAnimation(forKey: Self.fadeAnimationKey)
        state = .placeholder
        replaceContents(with: placeholder)
        applyStyle(slot, appearance: appearance, scale: scale, refreshBackground: true)
    }

    @MainActor
    func showFailure(
        key: DisplayImageKey, dynamicRange: DisplayImageDynamicRange,
        slot: DisplayImageSlot, appearance: DisplayAppearance, scale: CGFloat
    ) {
        removeAnimation(forKey: Self.fadeAnimationKey)
        state = .failed(key: key, dynamicRange: dynamicRange)
        applyStyle(slot, appearance: appearance, scale: scale, refreshBackground: true)
    }

    @MainActor
    func recordUpgradeFailure(requestedPixelSize: CGSize) {
        guard case .loaded(let key, let range, let current) = state else { return }
        state = .loaded(
            key: key, dynamicRange: range,
            satisfiedPixelSize: CGSize(
                width: max(current.width, requestedPixelSize.width),
                height: max(current.height, requestedPixelSize.height)))
    }

    @MainActor
    func resetForReuse() {
        removeAnimation(forKey: Self.fadeAnimationKey)
        generation &+= 1
        state = .placeholder
        appliedSlot = nil
        appliedAppearance = nil
        appliedScale = 0
        replaceContents(with: nil)
    }

    // Batch retired CGImages on MainActor and release them off-main on the next runloop turn,
    // after CA::Transaction::commit() drops its own reference, preventing main-thread VM stalls.
    @MainActor private static var retiredImages: [SharedCGImage] = []
    @MainActor private static var isImageDrainScheduled = false

    @MainActor
    static func discardRetiredImages() {
        guard !retiredImages.isEmpty else { return }
        let batch = retiredImages
        retiredImages.removeAll(keepingCapacity: true)
        releaseOffMain(consume batch)
    }

    @MainActor
    private func replaceContents(with shared: SharedCGImage?) {
        let old = currentImage
        if old === shared {
            if contents == nil, let shared { contents = shared.cgImage }
            return
        }
        currentImage = shared
        contents = shared?.cgImage
        guard let old else { return }
        Self.retiredImages.append(old)
        guard !Self.isImageDrainScheduled else { return }
        Self.isImageDrainScheduled = true
        Task { @MainActor in
            Self.isImageDrainScheduled = false
            Self.discardRetiredImages()
        }
    }

    @MainActor
    private func updateBackgroundAndOpacity(slot: DisplayImageSlot, appearance: DisplayAppearance) {
        let coversSlot = slot.contentMode == .aspectFill || slot.contentMode == .fill
        let opaqueImage = currentImage.map { slot.isOpaque || $0.isOpaque } ?? false
        if isShowingLoadedImage, coversSlot, opaqueImage {
            // Avoid combining backgroundColor + contents + cornerRadius + masksToBounds so Core
            // Animation composites rounded images in a single GPU pass with zero overdraw.
            backgroundColor = nil
            isOpaque = slot.cornerRadius == 0
        } else if didFailLoad {
            backgroundColor = (slot.failureColor ?? slot.placeholderColor).flatMap {
                appearance.colors.resolve($0)
            }
            isOpaque = false
        } else {
            backgroundColor = slot.placeholderColor.flatMap { appearance.colors.resolve($0) }
            isOpaque = false
        }
    }

    @MainActor
    private func applyDynamicRange(_ range: DisplayImageDynamicRange) {
        if #available(iOS 26.0, macOS 26.0, *) {
            preferredDynamicRange = range.caDynamicRange
        } else {
            #if os(macOS)
                wantsExtendedDynamicRangeContent = range != .standard
            #endif
        }
    }
}
