import AppKit
import ImageIO
import UniformTypeIdentifiers

@testable import AquaDisplay

/// Uses a list as people do while text streams into it, with AppKit's event loop, mouse tracking, and
/// display link running, and checks each time it comes to rest that the window shows the items.
@MainActor final class Storm {
    private let list: Window
    private var random: UInt64
    private var nextID = 0
    private var failures: [String] = []
    private var photos: [DisplayImageKey] = []
    private let words = ["alpha", "streaming", "café", "日本語", "مرحبا", "שלום", "👩🏽‍💻", "a\tb", "\n", "12:34", "long_identifier_0123456789"]

    init(seed: UInt64) {
        random = seed
        let behavior: ScrollBehavior = seed.isMultiple(of: 2) ? .bottomPinned : .default
        list = Window(
            DisplayController(configuration: DisplayConfiguration(scrollBehavior: behavior)),
            size: CGSize(width: 560, height: 680))
    }

    func run(steps: Int) async -> [String] {
        // In front, as AppKit stops the frames of a covered window, but out of the user's way.
        list.window.level = .floating
        list.window.alphaValue = 0.02
        list.window.ignoresMouseEvents = true
        list.window.orderFrontRegardless()
        photos = (0..<60).compactMap(photo)
        list.document.imageProvider = URLDisplayImageProvider()
        list.controller.setItems((0..<400).map { _ in message(60) })
        await check("start")
        for step in 0..<steps where failures.isEmpty {
            let action = await act()
            if step.isMultiple(of: 3) { await check("step \(step), after \(action)") }
        }
        list.controller.setSelection(nil)
        await check("the end")
        return failures
    }

    private func pick(_ count: Int) -> Int {
        random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((random >> 33) % UInt64(count))
    }

    private func text(_ count: Int) -> String { (0..<pick(count)).map { _ in words[pick(words.count)] }.joined(separator: " ") }

    private func message(_ count: Int) -> any DisplayItem {
        nextID += 1
        if pick(4) == 0 {
            return ImageItem(
                id: "p\(nextID)", key: photos[pick(photos.count)], aspectRatio: 4 / 3, insets: DisplayEdgeInsets(all: 8))
        }
        return TextItem(id: "m\(nextID)", text: text(count), insets: DisplayEdgeInsets(all: 8))
    }

    /// A file as large as a camera's, so that it can't be shown without decoding it first.
    private func photo(_ index: Int) -> DisplayImageKey? {
        let file = FileManager.default.temporaryDirectory.appending(path: "aqua-mac-\(index).jpg")
        guard
            let context = CGContext(
                data: nil, width: 2400, height: 1800, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
            let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        for _ in 0..<200 {
            context.setFillColor(NSColor(hue: CGFloat(pick(100)) / 100, saturation: 0.6, brightness: 0.9, alpha: 1).cgColor)
            context.fillEllipse(in: CGRect(x: pick(2400), y: pick(1800), width: 300, height: 300))
        }
        context.makeImage().map { CGImageDestinationAddImage(destination, $0, nil) }
        return CGImageDestinationFinalize(destination) ? DisplayImageKey(file) : nil
    }

    /// Text arriving in the last message, or, now and then, a message coming or going above.
    private func stream() {
        let controller = list.controller
        let last = controller.items.count - 1
        switch pick(8) {
        case 0: controller.replaceItems((last + 1)..<(last + 1), with: [message(30)])
        case 1: controller.replaceItems(0..<pick(3), with: [message(60)])
        default:
            guard let item = controller.items[last] as? TextItem else { return }
            let longer = item.content.text + " " + text(12)
            controller.updateItems([(last, TextItem(id: item.id, text: longer, insets: DisplayEdgeInsets(all: 8)))])
        }
    }

    private func act() async -> String {
        let (controller, document, window) = (list.controller, list.document, list.window)
        switch pick(12) {
        case 0:
            for _ in 0..<5 { await wheel(Int32(pick(7)) - 3) }
            return "wheel"
        case 1, 2:
            await drag(clicks: 1 + pick(3))
            return "drag"
        case 3:
            let size = CGSize(width: 320 + pick(500), height: 300 + pick(500))
            window.setContentSize(size)
            return "resize to \(size)"
        case 4:
            window.appearance = NSAppearance(named: pick(2) == 0 ? .aqua : .darkAqua)
            return "appearance"
        case 5:
            window.contentView = nil
            stream()
            await pause(10)
            window.contentView = list.scrollView
            return "leaving and entering the window"
        case 6:
            if controller.selection == nil { document.selectAll(nil) } else { controller.setSelection(nil) }
            return "select all or none"
        case 7:
            controller.jumpToEnd(animated: pick(2) == 0)
            return "jump to end"
        case 8, 9:
            // Up to 200,000 points a second, turning around on the way.
            let speed = [100, 400, 1_600][pick(3)]
            for index in 0..<40 {
                await wheel(Int32(index / 10 % 2 == 0 ? speed : -speed), units: .pixel)
            }
            return "fling of \(speed) points at a time"
        case 10:
            for _ in 0..<12 {
                document.scroll(CGPoint(x: 0, y: pick(max(1, Int(document.frame.height)))))
                stream()
                await pause(pick(20))
            }
            return "jumps"
        default:
            for _ in 0..<4 { stream(); await pause(pick(20)) }
            return "stream"
        }
    }

    private func wheel(_ distance: Int32, units: CGScrollEventUnit = .line) async {
        let event = CGEvent(
            scrollWheelEvent2Source: nil, units: units, wheelCount: 1, wheel1: distance, wheel2: 0, wheel3: 0)
        if let event = event.flatMap(NSEvent.init(cgEvent:)) { list.scrollView.scrollWheel(with: event) }
        stream()
        await pause(8)
    }

    /// Posts the events, so that the view tracks the mouse in AppKit's nested loop while text streams.
    private func drag(clicks: Int) async {
        let visible = list.scrollView.contentView.documentVisibleRect
        func post(_ type: NSEvent.EventType) {
            let point = CGPoint(x: CGFloat(pick(560)), y: visible.minY + CGFloat(pick(Int(visible.height) + 120)) - 60)
            let event = NSEvent.mouseEvent(
                with: type, location: list.document.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: list.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: 1)
            if let event { NSApp.postEvent(event, atStart: false) }
        }
        post(.leftMouseDown)
        for _ in 0..<(2 + pick(8)) {
            await pause(16)
            post(.leftMouseDragged)
            stream()
        }
        await pause(16)
        post(.leftMouseUp)
        await pause(30)
    }

    /// Waits until nothing is pending, then compares the window with the items.
    private func check(_ moment: String) async {
        let (controller, visible) = (list.controller, { self.list.scrollView.contentView.documentVisibleRect })
        func layers() -> [DisplayItemLayer] {
            (list.document.subviews.first { $0 is DisplayItemsView }?.layer?.sublayers ?? [])
                .compactMap { $0 as? DisplayItemLayer }.filter { !$0.isHidden }
        }
        func pending() -> [String] {
            var pending: [String] = []
            if controller.desiredFrameUpdates {
                pending.append(
                    "frames (\(controller.activity), scrolling \(controller.isLiveScrolling), resizing \(controller.isLiveWidthResizing), "
                        + "jumping \(controller.endJump != nil), results \(controller.hasPendingInboxDrain))")
            }
            if controller.isAwaitingInitialAlignment { pending.append("first alignment") }
            if controller.selection == nil, controller.queue.isBackfillPaused || controller.backfill != .idle {
                pending.append("offscreen work")
            }
            let shown = layers().filter { $0.frame.intersects(visible()) }.flatMap(\.imageLayers)
            if !shown.allSatisfy({ $0.isShowingImage || $0.distance >= 0 }) { pending.append("photos") }
            return pending
        }
        var quiet = 0
        for _ in 0..<1_000 where quiet < 10 {
            await pause(8)
            quiet = pending().isEmpty ? quiet + 1 : 0
        }
        func fail(_ what: String) { failures.append("\(moment): \(what)") }
        if !pending().isEmpty { return fail("still waiting for \(pending())") }
        if abs(list.document.frame.height - controller.layout.totalHeight) > 0.5 { fail("the document has the wrong height") }
        let layers = layers()
        for index in controller.layout.indices(overlapping: visible()) {
            let (item, frame) = (controller.items[index], controller.layout.frame(forItemAt: index))
            let shown = layers.filter { $0.itemID == item.id }
            guard shown.count == 1, let layer = shown.first else { fail("\(item.id) is shown \(shown.count) times"); continue }
            if abs(layer.frame.minY - frame.minY) > 0.5 || abs(layer.frame.height - frame.height) > 0.5 {
                fail("\(item.id) is at \(layer.frame), not \(frame)")
            }
            if item is ImageItem, layer.imageLayers.count != 1 { fail("\(item.id) has \(layer.imageLayers.count) photos") }
            if (layer.content as? any SelectablePreparedItem)?.selectableString != (item as? TextItem)?.content.text {
                fail("\(item.id) shows old text")
            }
            let bands = (layer.sublayers ?? []).compactMap { $0 as? DisplayBandLayer }
                .filter { $0.frame.offsetBy(dx: layer.frame.minX, dy: layer.frame.minY).intersects(visible()) }
            if !bands.allSatisfy(\.isCurrent) { fail("\(item.id) isn't drawn") }
        }
    }
}
