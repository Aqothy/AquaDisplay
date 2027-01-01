import CoreGraphics
import Foundation
import IOSurface
import QuartzCore
import Synchronization

@testable import AquaDisplay
@testable import AquaText

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// A real platform host (`DisplayDocumentView` in an `NSScrollView`, or `DisplayScrollView`) in an
/// offscreen window, driven the same way on macOS and iOS.
@MainActor
final class HostRig {
    let controller: DisplayController
    private let overlays = LabelOverlayProvider()
    private let pictures = PictureProvider()
    private(set) var isWideGamut = false
    /// Whether another window hides this one.
    private(set) var isCovered = false
    var isVoiceOverOn = false
    /// The links that the browser would have opened.
    private(set) var opened: [URL] = []

    #if os(macOS)
        private(set) var window: ScriptedWindow
        let scrollView = NSScrollView()
        let view: DisplayDocumentView
    #else
        private(set) var window: UIWindow
        let view: DisplayScrollView
    #endif

    init(
        controller: DisplayController, size: CGSize, insets: (top: CGFloat, bottom: CGFloat) = (0, 0),
        scale: CGFloat = 2, isRightToLeft: Bool = false
    ) {
        self.controller = controller
        if controller.longestWait > 0 { controller.waitsForLayouts() }
        // Fixed colors, so a run doesn't depend on the machine's appearance settings.
        controller.appearanceProvider = { [weak controller] base in
            HostRig.appearance(
                isDark: controller?.appearance.isDark ?? false, theme: base.theme,
                themeVersion: base.themeVersion)
        }
        #if os(macOS)
            view = DisplayDocumentView(controller: controller)
            window = Self.makeWindow(size)
            scrollView.frame = NSRect(origin: .zero, size: size)
            scrollView.automaticallyAdjustsContentInsets = false
            scrollView.documentView = view
        #else
            view = DisplayScrollView(controller: controller)
            window = Self.makeWindow(size)
            view.frame = window.bounds
        #endif
        #if os(macOS)
            view.mounter.overlayHost.isVoiceOverOn = { [weak self] in self?.isVoiceOverOn ?? false }
        #endif
        if isRightToLeft {
            #if os(macOS)
                (scrollView.userInterfaceLayoutDirection, view.userInterfaceLayoutDirection) = (.rightToLeft, .rightToLeft)
            #else
                view.semanticContentAttribute = .forceRightToLeft
                view.traitOverrides.layoutDirection = .rightToLeft
            #endif
        }
        view.openURL = { [weak self] in self?.opened.append($0) }
        view.overlayProvider = overlays
        view.imageProvider = pictures
        setInsets(insets)
        setScale(scale)
        setWideGamut(false)
        attach()
    }

    static func appearance(isDark: Bool, theme: (any Sendable)?, themeVersion: Int) -> DisplayAppearance {
        let ink = CGColor(srgbRed: isDark ? 1 : 0, green: isDark ? 1 : 0, blue: isDark ? 1 : 0, alpha: 1)
        let tint = CGColor(srgbRed: 0.2, green: 0.4, blue: 0.9, alpha: 0.4)
        let card = CGColor(srgbRed: 0.5, green: 0.7, blue: 0.6, alpha: 1)
        return DisplayAppearance(
            isDark: isDark, selectionColor: tint, inactiveSelectionColor: tint,
            colors: TextColorMap(primary: ink, secondary: card, tertiary: ink), theme: theme,
            themeVersion: themeVersion)
    }

    // MARK: Driving

    #if os(macOS)
        private static func makeWindow(_ size: CGSize) -> ScriptedWindow {
            let window = ScriptedWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered,
                defer: false)
            window.isReleasedWhenClosed = false
            window.colorSpace = .sRGB
            return window
        }
    #else
        private static func makeWindow(_ size: CGSize) -> UIWindow {
            UIWindow(frame: CGRect(origin: .zero, size: size))
        }
    #endif

    /// Moves the view straight to a new window, which tells it only that it has another one.
    func moveToNewWindow() {
        #if os(macOS)
            let old = window
            window = Self.makeWindow(old.frame.size)
            window.scale = old.scale
            window.colorSpace = old.colorSpace
            window.isCovered = isCovered
        #else
            window = Self.makeWindow(window.bounds.size)
        #endif
        attach()
    }

    var isAttached: Bool { controller.host != nil }

    func attach() {
        #if os(macOS)
            window.contentView = scrollView
        #else
            window.addSubview(view)
        #endif
        layOut()
    }

    func detach() {
        #if os(macOS)
            window.contentView = nil
        #else
            view.removeFromSuperview()
        #endif
    }

    func layOut() {
        #if os(macOS)
            view.needsLayout = true
            window.layoutIfNeeded()
        #else
            view.setNeedsLayout()
            view.layoutIfNeeded()
        #endif
    }

    func resize(to size: CGSize) {
        #if os(macOS)
            window.setContentSize(size)
            scrollView.frame = NSRect(origin: .zero, size: size)
        #else
            window.frame = CGRect(origin: .zero, size: size)
            view.frame = window.bounds
        #endif
        layOut()
    }

    func setInsets(_ insets: (top: CGFloat, bottom: CGFloat)) {
        #if os(macOS)
            scrollView.contentInsets = NSEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        #else
            view.setViewportInsets(UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0))
        #endif
        layOut()
    }

    /// Starts or ends a scroll gesture. UIKit has no way to do that from outside.
    func setLiveScrolling(_ isOn: Bool) {
        #if os(macOS)
            guard isOn != view.isLiveScrolling, isAttached else { return }
            if !isOn { scroll(to: controller.viewportTop) }
            NotificationCenter.default.post(
                name: isOn ? NSScrollView.willStartLiveScrollNotification : NSScrollView.didEndLiveScrollNotification,
                object: scrollView)
        #endif
    }

    func setCovered(_ isCovered: Bool) {
        self.isCovered = isCovered
        #if os(macOS)
            window.isCovered = isCovered
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        #endif
    }

    /// Moves the window to a display with this scale.
    func setScale(_ scale: CGFloat) {
        #if os(macOS)
            window.scale = scale
            for view in [scrollView, view] { view.viewDidChangeBackingProperties() }
        #else
            view.traitOverrides.displayScale = scale
            view.updateTraitsIfNeeded()
        #endif
        layOut()
    }

    /// Makes `size` the theme, on iOS as an app does that follows the text size in Settings.
    func setTextSize(_ size: Int) {
        let setTheme: @MainActor () -> Void = { [controller] in controller.setTheme(size, version: controller.appearance.themeVersion + 1) }
        #if os(macOS)
            setTheme()
        #else
            controller.onEnvironmentChange = setTheme
            view.traitOverrides.preferredContentSizeCategory = size == 1 ? .extraExtraExtraLarge : .accessibilityExtraExtraExtraLarge
            view.updateTraitsIfNeeded()
        #endif
        layOut()
    }

    /// Moves the window to a display that shows more colors than sRGB, or no more.
    func setWideGamut(_ isWide: Bool) {
        isWideGamut = isWide
        #if os(macOS)
            window.colorSpace = isWide ? .displayP3 : .sRGB
            for view in [scrollView, view] { view.viewDidChangeBackingProperties() }
        #else
            view.traitOverrides.displayGamut = isWide ? .P3 : .SRGB
            view.updateTraitsIfNeeded()
        #endif
        layOut()
    }

    /// The first pixel of each bitmap on show, in the bitmap's own color space.
    var firstPixels: [[UInt8]] {
        bands.compactMap { band in
            guard let surface = band.contents as? IOSurface else { return nil }
            surface.lock(options: .readOnly, seed: nil)
            defer { surface.unlock(options: .readOnly, seed: nil) }
            return (0..<4).map { surface.baseAddress.load(fromByteOffset: $0, as: UInt8.self) }
        }
    }

    /// Scrolls as a reader does: the platform view moves and tells the controller. A gesture can pull it past an edge.
    func scroll(to top: CGFloat, pull: CGFloat = 0) {
        let viewport = view.viewport ?? DisplayViewport(size: .zero)
        let end = max(0, controller.layout.totalHeight - viewport.visibleHeight)
        let target = top <= 0 ? -pull : min(top, end) + (top >= end ? pull : 0)
        #if os(macOS)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: target - viewport.topInset))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        #else
            view.contentOffset = CGPoint(x: 0, y: target - viewport.topInset)
        #endif
    }

    /// Scrolls the mounted code blocks sideways as a reader does.
    func scrollCode(to x: CGFloat) {
        for region in view.scrollableRegions.values {
            #if os(macOS)
                let limit = (region.documentView?.frame.width ?? 0) - region.contentView.bounds.width
                region.contentView.scroll(to: NSPoint(x: min(x, max(0, limit)), y: 0))
                region.reflectScrolledClipView(region.contentView)
            #else
                region.contentOffset.x = min(x, max(0, region.contentSize.width - region.bounds.width))
            #endif
        }
    }

    /// Not by posting a memory warning, which would empty the image caches of the tests beside this one.
    func releaseMemory() { view.releaseOffscreenMemory() }

    /// Runs frames until no work is left, as a display link would. Returns what is still pending if
    /// that takes longer than `timeout` and 500 frames: on a busy machine time passes without any.
    func settle(timeout: Duration = .seconds(60)) async -> String? {
        let deadline = ContinuousClock.now + timeout
        var (quiet, frames) = (0, 0)
        while quiet < 4 {
            frames += 1
            if frames > 500, ContinuousClock.now > deadline { return "did not settle: \(pendingWork)" }
            if controller.needsFrameUpdates { controller.frameDidTick() }
            layOut()
            quiet = pendingWork.isEmpty ? quiet + 1 : 0
            try? await Task.sleep(for: .milliseconds(1))
        }
        return nil
    }

    private var pendingWork: String {
        let c = controller
        var pending: [String] = []
        if c.isAwaitingInitialAlignment, !c.items.isEmpty, c.itemWidth > 0 { pending.append("reveal") }
        if c.needsFrameUpdates { pending.append("frames") }
        if c.layoutAhead != nil { pending.append("layout ahead") }
        if c.rest != nil { pending.append("rest") }
        // Bands in view are drawn before they show; ones just outside may still be drawing.
        if bands.contains(where: { $0.isPending && !$0.isCurrent }) { pending.append("bands") }
        if !c.lateLayouts.isEmpty { pending.append("late layouts") }
        if !view.mounter.imageHost.loads.isEmpty { pending.append("images") }
        return pending.joined(separator: ", ")
    }

    /// Where the drawings of items are, in the document.
    var bandFrames: [CGRect] { bands.map { $0.convert($0.bounds, to: view.mounter.container) } }

    /// The items that show anything, and where.
    var shownItemFrames: [(id: String, frame: CGRect)] {
        (view.mounter.container.sublayers ?? []).compactMap { $0 as? DisplayItemLayer }.filter { !$0.isHidden }
            .compactMap { layer in layer.itemID.map { ($0, layer.frame) } }
    }

    private var bands: [DisplayBandLayer] {
        Self.descendants(of: view.mounter.container).compactMap { $0 as? DisplayBandLayer }
    }

    // MARK: Observing

    var visibleRect: CGRect {
        #if os(macOS)
            scrollView.contentView.documentVisibleRect
        #else
            CGRect(x: 0, y: view.contentOffset.y, width: view.bounds.width, height: view.bounds.height)
        #endif
    }

    /// Everything a reader sees, in viewport coordinates.
    func snapshot() -> HostSnapshot {
        let visible = visibleRect
        var snapshot = HostSnapshot(size: visible.size, scale: view.scale, isWideGamut: isWideGamut)
        snapshot.draw { canvas in
            canvas.translateBy(x: -visible.minX, y: -visible.minY)
            // `render(in:)` goes by the order in which layers were added, and the screen by their `zPosition`.
            func drawSublayers(of layer: CALayer, _ draw: (CALayer) -> Void) {
                for layer in (layer.sublayers ?? []).sorted(by: { $0.zPosition < $1.zPosition }) where !layer.isHidden {
                    canvas.saveGState()
                    canvas.translateBy(x: layer.frame.minX, y: layer.frame.minY)
                    draw(layer)
                    canvas.restoreGState()
                }
            }
            drawSublayers(of: view.mounter.container) { item in drawSublayers(of: item) { $0.render(in: canvas) } }
        }
        for case let item as DisplayItemLayer in view.mounter.container.sublayers ?? [] where !item.isHidden {
            snapshot.describe("item \(item.itemID ?? "none")", at: item.frame.offsetBy(dx: -visible.minX, dy: -visible.minY))
        }
        for (id, region) in view.scrollableRegions {
            let frame = region.frame.offsetBy(dx: -visible.minX, dy: -visible.minY)
            snapshot.describe("region \(id) x \(Int(region.scrollX.rounded()))", at: frame)
            for case let item as DisplayItemLayer in Self.descendants(of: Self.layer(of: region)) {
                snapshot.draw { canvas in
                    canvas.clip(to: frame)
                    canvas.translateBy(x: frame.minX - region.scrollX + item.frame.minX, y: frame.minY + item.frame.minY)
                    item.render(in: canvas)
                }
            }
        }
        for label in overlays.visibleLabels {
            snapshot.describe("overlay \(label.text)", at: label.view.frame.offsetBy(dx: -visible.minX, dy: -visible.minY))
        }
        return snapshot
    }

    /// What a reader should see, worked out from the items alone: each one is prepared again and drawn
    /// in one pass, without layers, bands, pools, or the controller's caches.
    func reference() -> HostSnapshot {
        let visible = visibleRect
        let constraint = controller.layout.constraint(forViewportWidth: visible.width)
        let context = DisplayContext(appearance: controller.appearance)
        var snapshot = HostSnapshot(size: visible.size, scale: view.scale, isWideGamut: isWideGamut)
        let ends = [controller.selection?.anchor, controller.selection?.focus].compactMap { end in
            end.flatMap { end in
                controller.items.firstIndex { $0.id == end.itemID }.map { (index: $0, offset: end.offset) }
            }
        }.sorted { ($0.index, $0.offset) < ($1.index, $1.offset) }
        for (index, item) in controller.items.enumerated() {
            let place = controller.layout.frame(forItemAt: index).offsetBy(dx: -visible.minX, dy: -visible.minY)
            // Marks and backgrounds of a row beside the view can reach into it.
            guard place.insetBy(dx: 0, dy: -30).intersects(CGRect(origin: .zero, size: visible.size)) else { continue }
            let content = item.prepare(for: constraint, context: context, previous: nil)
            var range = 0..<0
            // On iOS, UIKit draws the highlight from other rects, which have their own tests.
            if view.mounter.drawsSelection, let selectable = item as? any SelectableDisplayItem,
                selectable.isSelectable, ends.count == 2,
                (ends[0].index...ends[1].index).contains(index)
            {
                let length = selectable.selectableUTF16Length(context: context) ?? 0
                let start = index == ends[0].index ? ends[0].offset : 0
                range = start..<max(start, index == ends[1].index ? ends[1].offset : length)
            }
            let region = (content as? any ScrollableRegionPreparedItem)?.scrollableRegion
            snapshot.describe("item \(item.id)", at: place)
            snapshot.add(content, at: place, selected: region == nil ? range : 0..<0, context: context, clip: nil)
            if let region {
                let frame = region.frame.offsetBy(dx: place.minX, dy: place.minY)
                let x = min(controller.scrollableRegionOffsets[item.id] ?? 0, region.contentWidth - frame.width)
                snapshot.describe("region \(item.id) x \(Int(x.rounded()))", at: frame)
                let body = CGRect(x: frame.minX - x, y: frame.minY, width: region.contentWidth, height: frame.height)
                snapshot.add(region.content, at: body, selected: range, context: context, clip: frame)
            }
            for slot in (content as? any OverlayPreparedItem)?.overlaySlots() ?? [] {
                snapshot.describe("overlay \(slot.payload)", at: slot.frame.offsetBy(dx: place.minX, dy: place.minY))
            }
        }
        return snapshot
    }

    private static func layer(of view: DisplayPlatformView) -> CALayer? { view.layer }

    private static func descendants(of layer: CALayer?) -> [CALayer] {
        (layer?.sublayers ?? []).flatMap { [$0] + descendants(of: $0) }
    }
}

#if os(macOS)
    /// Hands mouse tracking the events a test queued. A real `nextEvent` loop stops the main run
    /// loop, after which Swift's async `main` exits the test process with status 0.
    final class ScriptedWindow: NSWindow {
        var events: [NSEvent] = []
        var scale: CGFloat = 2
        var isCovered = false

        override var occlusionState: NSWindow.OcclusionState { isCovered ? [] : .visible }
        override var backingScaleFactor: CGFloat { scale }

        override func nextEvent(matching mask: NSEvent.EventTypeMask) -> NSEvent? {
            events.isEmpty ? nil : events.removeFirst()
        }

        /// `NSTextView` asks this way, and keeps asking until the mouse is up.
        override func nextEvent(
            matching mask: NSEvent.EventTypeMask, until expiration: Date?, inMode mode: RunLoop.Mode, dequeue: Bool
        ) -> NSEvent? {
            guard let event = events.first, mask.contains(NSEvent.EventTypeMask(rawValue: 1 << event.type.rawValue))
            else { return nil }
            return dequeue ? events.removeFirst() : event
        }

        override func postEvent(_ event: NSEvent, atStart: Bool) {
            events.insert(event, at: atStart ? 0 : events.count)
        }
    }
#endif

/// What a host shows: the picture its layers make, and where its items and views are.
struct HostSnapshot {
    let size: CGSize
    let scale: CGFloat
    /// The display's own, as colors are rounded differently in another.
    private let colorSpace: CGColorSpace
    private let width: Int
    private var pixels: [UInt32]
    private(set) var structure: Set<String> = []

    init(size: CGSize, scale: CGFloat, isWideGamut: Bool) {
        self.size = size
        self.scale = scale
        colorSpace = DisplayRasterizer.colorSpace(isWideGamut: isWideGamut)
        width = Int((size.width * scale).rounded())
        pixels = Array(repeating: 0, count: max(0, width * Int((size.height * scale).rounded())))
    }

    /// Notes something at `frame`, if a reader can see it.
    mutating func describe(_ name: String, at frame: CGRect) {
        guard frame.intersects(CGRect(origin: .zero, size: size)) else { return }
        func tenth(_ value: CGFloat) -> CGFloat { (value * 10).rounded() / 10 }
        structure.insert(
            "\(name) (\(tenth(frame.minX)), \(tenth(frame.minY)), \(tenth(frame.width)), \(tenth(frame.height)))")
    }

    /// Paints over the picture in viewport points, y down.
    mutating func draw(_ body: (CGContext) -> Void) {
        let (width, height, scale, colorSpace) = (width, pixels.count / max(1, width), scale, colorSpace)
        pixels.withUnsafeMutableBytes { buffer in
            guard
                let canvas = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            canvas.translateBy(x: 0, y: CGFloat(height))
            canvas.scaleBy(x: scale, y: -scale)
            body(canvas)
        }
    }

    /// Draws an item as it should look: its background, the highlight, then its text.
    @MainActor
    mutating func add(
        _ content: any DisplayPreparedItem, at frame: CGRect, selected: Range<Int>, context: DisplayContext, clip: CGRect?
    ) {
        let (scale, bounds) = (scale, CGRect(origin: .zero, size: size))
        func aligned(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        draw { canvas in
            canvas.clip(to: clip ?? bounds)
            canvas.translateBy(x: aligned(frame.minX), y: aligned(frame.minY))
            if let shape = content.backgroundShape, let fill = context.colors.resolve(shape.fill) {
                canvas.setFillColor(fill)
                canvas.addPath(
                    CGPath(
                        roundedRect: shape.frame, cornerWidth: shape.cornerRadius, cornerHeight: shape.cornerRadius,
                        transform: nil))
                canvas.fillPath()
            }
            // As in Apple's text view, the highlight of a line is behind the images in it.
            func drawImages(inText: Bool) {
                for slot in (content as? any ImagePreparedItem)?.imageSlots() ?? [] where (content is TextItem.Prepared) == inText {
                    guard case .key(let key, _) = slot.source else { continue }
                    guard let color = PictureProvider.color(of: key) ?? slot.placeholderColor.flatMap(context.colors.resolve)
                    else { continue }
                    canvas.setFillColor(color)
                    canvas.fill(slot.frame)
                }
            }
            drawImages(inText: false)
            if !selected.isEmpty, let selectable = content as? any SelectablePreparedItem {
                canvas.setFillColor(context.appearance.selectionColor)
                canvas.saveGState()
                canvas.clip(to: CGRect(origin: .zero, size: frame.size))
                canvas.fill(selectable.selectionRects(for: selected))
                canvas.restoreGState()
            }
            canvas.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            canvas.beginTransparencyLayer(auxiliaryInfo: nil)
            content.draw(in: canvas, clip: canvas.boundingBoxOfClipPath, displayContext: context)
            canvas.endTransparencyLayer()
            drawImages(inText: true)
        }
    }

    /// The first difference from `other`, or `nil` when a reader couldn't tell them apart. Channels
    /// may differ by `tolerance`, for pictures blended in another order.
    func difference(from other: HostSnapshot, tolerance: Int = 0) -> String? {
        if structure != other.structure {
            return "shows \(structure.subtracting(other.structure).sorted().prefix(4)) instead of "
                + "\(other.structure.subtracting(structure).sorted().prefix(4))"
        }
        guard size == other.size, scale == other.scale else { return "size" }
        let differing = rowsUnlike(other).flatMap { $0..<($0 + width) }.filter { i in
            let (a, b) = (pixels[i], other.pixels[i])
            return stride(from: 0, to: 32, by: 8).contains {
                abs(Int(a >> $0 & 0xFF) - Int(b >> $0 & 0xFF)) > tolerance
            }
        }
        guard let first = differing.first else { return nil }
        let (xs, ys) = (differing.map { CGFloat($0 % width) / scale }, differing.map { CGFloat($0 / width) / scale })
        let area = "x \(xs.min() ?? 0)...\(xs.max() ?? 0), y \(ys.min() ?? 0)...\(ys.max() ?? 0)"
        let colors = "\(String(pixels[first], radix: 16)) not \(String(other.pixels[first], radix: 16))"
        return "\(differing.count) pixels differ (\(colors)) in \(area) among \(structure.sorted())"
    }

    /// Where each row starts that isn't the same in `other`. Few aren't, and under a sanitizer a loop
    /// over all pixels would take longer than everything it checks.
    private func rowsUnlike(_ other: HostSnapshot) -> [Int] {
        pixels.withUnsafeBufferPointer { a in
            other.pixels.withUnsafeBufferPointer { b in
                stride(from: 0, to: a.count, by: width).filter { row in
                    let (left, right) = (a.baseAddress?.advanced(by: row), b.baseAddress?.advanced(by: row))
                    return memcmp(left, right, width * MemoryLayout<UInt32>.stride) != 0
                }
            }
        }
    }
}

/// Pictures of one color each, some of which can't be loaded.
final class PictureProvider: DisplayImageProvider {
    private let cache = DisplayImageCache()

    static func key(_ number: Int) -> DisplayImageKey { DisplayImageKey("\(number)") }

    static func color(of key: DisplayImageKey) -> CGColor? {
        let number = Int(key.rawValue) ?? 0
        guard !number.isMultiple(of: 6) else { return nil }
        func channel(_ factor: Int) -> CGFloat { CGFloat(number * factor % 256) / 255 }
        return CGColor(srgbRed: channel(37), green: channel(101), blue: channel(59), alpha: 1)
    }

    func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage? {
        // Some take long enough for the next events to come first.
        if (Int(request.key.rawValue) ?? 0).isMultiple(of: 4) { try? await Task.sleep(for: .milliseconds(3)) }
        guard let color = Self.color(of: request.key)?.components else { return nil }
        let image = try? TestImageHelpers.makeSolidImage(
            width: Int(request.targetPixelSize.width), height: Int(request.targetPixelSize.height), r: color[0],
            g: color[1], b: color[2])
        if let image { cache.insert(image, for: request) }
        return image
    }

    func cachedImage(for request: DisplayImageRequest) -> CGImage? { cache.image(for: request) }
}

/// Overlay views that carry their slot's payload, so a snapshot can tell a stale one.
@MainActor
private final class LabelOverlayProvider: DisplayOverlayProvider {
    private var texts: [ObjectIdentifier: (view: DisplayPlatformView, text: String)] = [:]

    var visibleLabels: [(view: DisplayPlatformView, text: String)] {
        texts.values.filter { !$0.view.isHidden && $0.view.superview != nil }
    }

    func makeOverlayView(reuseIdentifier: String) -> DisplayPlatformView { DisplayPlatformView() }

    func configureOverlayView(_ view: DisplayPlatformView, for slot: DisplayOverlaySlot) {
        texts[ObjectIdentifier(view)] = (view, slot.payload as? String ?? "")
    }

    func prepareOverlayViewForReuse(_ view: DisplayPlatformView, reuseIdentifier: String) {
        texts[ObjectIdentifier(view)] = nil
    }
}
