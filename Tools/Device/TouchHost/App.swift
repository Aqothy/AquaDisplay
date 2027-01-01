import AquaDisplay
import AquaText
import ImageIO
import UIKit

/// A list for the UI tests to touch. A button for each mode shows a new list, to which that mode's change
/// happens meanwhile, and a label tells the tests what the reader sees.
final class ListController: UIViewController {
    static let modes = ["plain", "rest", "drag", "stream", "scroll", "voiceover", "links", "photos", "storm", "bar", "menu"]
    private let mode: String
    private lazy var controller = DisplayController(
        configuration: DisplayConfiguration(scrollBehavior: ["stream", "bar"].contains(mode) ? .bottomPinned : .default))
    private lazy var scrollView = DisplayScrollView(controller: controller)
    private let state = UILabel(frame: CGRect(x: 0, y: 60, width: 4, height: 4))
    private let buttons = Buttons()
    private var hasShrunk = false
    private var streamed = 0
    private var overlaps = 0
    private var pastEnd: CGFloat = 0
    private var pulls = 0
    private var taps = 0
    private var opened = 0
    private var marked = ""
    private var focused: [String] = []
    private var hasMovedFocus = false
    private var lateFrames = 0
    private var blankFrames = 0
    private var storm: Storm?
    private var lastFrame: CFTimeInterval = 0
    private var link: CADisplayLink?

    init(mode: String) {
        self.mode = mode
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scrollView)
        state.accessibilityIdentifier = "state"
        state.font = .systemFont(ofSize: 1)
        state.alpha = 0.02
        view.addSubview(state)
        // VoiceOver takes a while for each row, so few fill the screen.
        let words = mode == "voiceover" ? 70 : 3
        if mode == "photos" {
            scrollView.imageProvider = URLDisplayImageProvider()
            controller.setItems(photos(300))
        } else if mode == "storm" {
            scrollView.imageProvider = URLDisplayImageProvider()
            controller.setItems(
                photos(1000).enumerated().flatMap { index, photo -> [any DisplayItem] in
                    [photo, Storm.row(index)]
                })
            storm = Storm(scrollView, controller)
        } else if mode == "bar" {
            scrollView.verticalScrollIndicatorInsets.top = 100
            controller.setItems(
                (0..<2_000).map { index in
                    let words = String(repeating: "lorem ipsum ", count: index % 50 == 0 ? 4_000 : 40)
                    return Message(text: Self.row(index, words), hasButtons: false, guess: [0.2, 3, 0.5, 4, 1][index / 50 % 5])
                })
            controller.scrollToItem("r0")
        } else if mode == "menu" {
            controller.setItems((0..<20).flatMap { index -> [TextItem] in
                var bubble = TextItem(id: "b\(index)", text: "Bubble \(index)", insets: DisplayEdgeInsets(horizontal: 16, vertical: 12))
                (bubble.isSelectable, bubble.backgroundColor, bubble.cornerRadius) = (false, .secondary, 16)
                let table = TextItem(id: "t\(index)", text: "Table \(index)", insets: DisplayEdgeInsets(horizontal: 16, vertical: 12))
                return [Self.row(100 + index, String(repeating: "lorem ipsum ", count: 12)), bubble, Self.rowWithLink(4 * index + 3), table]
            })
            scrollView.itemMenu = { [weak self] target in
                // Other text is selected by a long press.
                if target.link == nil, target.itemID.hasPrefix("r") { return [] }
                return [DisplayMenuAction(title: "Mark", systemImage: "star") {
                    self?.marked = target.itemID + (target.link == nil ? "" : " link")
                }]
            }
        } else if mode == "links" {
            controller.setItems((0..<20).map(Self.rowWithLink))
        } else {
            let rows = (0..<(mode == "scroll" ? 2_000 : 80)).map {
                Self.row($0, String(repeating: "lorem ipsum ", count: words + $0 % 9))
            }
            scrollView.overlayProvider = buttons
            controller.setItems(
                mode == "voiceover"
                    ? rows.enumerated().map { Message(text: $0 % 4 == 2 ? Self.rowWithButton($0) : $1, hasButtons: $0 % 2 == 1) }
                    : rows)
        }
        scrollView.openURL = { [weak self] _ in self?.opened += 1 }
        scrollView.onTapItem = { [weak self] _, _ in
            self?.taps += 1
            return false
        }
        controller.onDidShow = { [weak self] in
            guard let self, ["rest", "drag"].contains(mode) else { return }
            controller.jumpToEnd()
        }
        for (index, name) in Self.modes.enumerated() {
            let button = UIButton(frame: CGRect(x: 20 + index * 37, y: 50, width: 34, height: 20))
            button.accessibilityIdentifier = name
            button.addAction(
                UIAction { [weak self] _ in
                    self?.link?.invalidate()
                    self?.view.window?.rootViewController = ListController(mode: name)
                }, for: .touchUpInside)
            view.addSubview(button)
        }
        // VoiceOver starts on the first of them, and has no use for the buttons.
        if UIAccessibility.isVoiceOverRunning { view.accessibilityElements = [scrollView, state] }
        link = CADisplayLink(target: self, selector: #selector(frame))
        link?.add(to: .main, forMode: .common)
        NotificationCenter.default.addObserver(
            self, selector: #selector(focusMoved), name: UIAccessibility.elementFocusedNotification, object: nil)
    }

    /// Files as large as the camera's, so that none can be shown without decoding it first.
    private func photos(_ count: Int) -> [ImageItem] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 4032, height: 3024), format: format).image { context in
            for _ in 0..<4000 {
                UIColor(hue: .random(in: 0...1), saturation: 0.6, brightness: 0.9, alpha: 0.5).setFill()
                let size = CGFloat.random(in: 10...400)
                context.cgContext.fillEllipse(
                    in: CGRect(x: .random(in: -200...4032), y: .random(in: -200...3024), width: size, height: size))
            }
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "photos")
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = folder.appending(path: "0.jpg")
        try? photo.jpegData(compressionQuality: 0.85)?.write(to: first)
        return (0..<count).map { index in
            let file = folder.appending(path: "\(index).jpg")
            if index > 0 { try? FileManager.default.copyItem(at: first, to: file) }
            return ImageItem(
                id: "p\(index)", source: .key(DisplayImageKey(file)), sizing: .aspectRatio(4 / 3),
                insets: DisplayEdgeInsets(horizontal: 0, vertical: 4), placeholderColor: .secondary)
        }
    }

    /// Every other row has a link.
    private static func rowWithLink(_ index: Int) -> TextItem {
        let font = TextFont.system(size: UIFont.preferredFont(forTextStyle: .body).pointSize)
        var styled = StyledText("Row \(index) is about ", font: font)
        let style = TextRunStyle(linkIndex: index % 2 == 1 ? URL(string: "https://example.com/\(index)").map { styled.link($0) } : nil)
        if index % 4 == 1 {
            // A chip with a link.
            styled.append(TextAttachment(size: CGSize(width: 60, height: 20), centeredIn: font, text: "Link \(index)"), font: font, style: style)
        } else {
            styled.append("Link \(index)", font: font, style: style)
        }
        return TextItem(id: "r\(index)", styledText: styled, insets: DisplayEdgeInsets(horizontal: 16, vertical: 6))
    }

    /// A button in the first line of the text.
    private static func rowWithButton(_ index: Int) -> TextItem {
        let font = TextFont.system()
        var text = StyledText("Row \(index) ", font: font)
        let button = AttachedView(reuseIdentifier: "button", payload: "Copy \(index)")
        text.append(TextAttachment(size: CGSize(width: 24, height: 24), centeredIn: font, text: "Copy", content: button), font: font)
        text.append(String(repeating: " lorem ipsum", count: 40), font: font)
        return TextItem(id: "r\(index)", styledText: text, insets: DisplayEdgeInsets(horizontal: 16, vertical: 6))
    }

    static func row(_ index: Int, _ text: String) -> TextItem {
        TextItem(id: "r\(index)", text: "Row \(index) \(text)", insets: DisplayEdgeInsets(horizontal: 16, vertical: rowMargin))
    }

    /// Above and below the text of a row, where nothing is drawn.
    static let rowMargin: CGFloat = 6

    @objc private func focusMoved(_ note: Notification) {
        let element = note.userInfo?[UIAccessibility.focusedElementUserInfoKey] as? NSObject
        guard element !== state, let label = element?.accessibilityLabel else { return }  // Focus leaves an element first.
        focused.append(label.split(separator: " ").prefix(2).joined(separator: " "))
        hasMovedFocus = true
        guard mode == "links", label.hasPrefix("Link") else { return }
        let count = controller.items.count
        controller.replaceItems(count..<count, with: [Self.row(count, "arrives while VoiceOver is on a link")])
    }

    /// Where on the screen the ends of the selection are.
    private func handles() -> String {
        guard let selection = controller.selection else { return "" }
        return [selection.anchor, selection.focus].compactMap(onScreen).joined(separator: ",")
    }

    private func onScreen(_ position: TextPosition) -> String? {
        controller.caretRect(for: position).map { "\(Int($0.midX)),\(Int($0.midY - scrollView.contentOffset.y))" }
    }

    /// The offset at which the list ends.
    private var end: CGFloat {
        let inset = scrollView.adjustedContentInset
        return max(-inset.top, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
    }

    @objc private func frame(_ link: CADisplayLink) {
        if lastFrame > 0, scrollView.isDecelerating || scrollView.isDragging,
            link.timestamp - lastFrame > 1.5 * link.duration { lateFrames += 1 }
        lastFrame = link.timestamp
        let shown = ["photos", "storm"].contains(mode) ? Shown(in: scrollView) : nil
        if shown?.blankPhoto == true { blankFrames += 1 }
        if let storm, let shown, storm.isRunning {
            let hadBegun = storm.began > 0
            storm.frame(link, shown, overlaps: overlapsOnScreen())
            if hadBegun { return }
        }
        let count = controller.items.count
        let shrinksNow = mode == "rest" && scrollView.isTracking || mode == "drag" && scrollView.isDragging
        if shrinksNow, !hasShrunk {
            hasShrunk = true
            controller.replaceItems((count - 12)..<count, with: [])
        }
        let past = max(0, scrollView.contentOffset.y - end)
        // Pixels are thirds of a point.
        if scrollView.isTracking, past < pastEnd - 0.5 { pulls += 1 }
        pastEnd = past
        if mode == "stream", streamed < 300 || scrollView.isTracking {
            streamed += streamed < 300 ? 3 : 1
            controller.replaceItems(79..<count, with: [Self.row(79, String(repeating: "streamed words ", count: streamed))])
        }
        if mode == "bar", scrollView.isTracking {
            // The finger has moved the rows for the next frame already, which is laid out before it is shown.
            scrollView.layoutIfNeeded()
            if Shown(in: scrollView, isNext: true).missesRows { blankFrames += 1 }
        }
        if overlapsOnScreen() { overlaps += 1 }
        let text = [
            "ready=\(controller.isAwaitingInitialAlignment ? "" : mode)", "shrunk=\(hasShrunk)", "streamed=\(streamed)",
            "overlaps=\(overlaps)", "following=\(controller.isFollowing)", "late=\(lateFrames)", "blank=\(blankFrames)",
            "photos-shown=\(shown.map { !$0.blankPhoto && !$0.missesRows } ?? false)", "storm=\(storm?.report ?? "")",
            "moving=\(scrollView.isTracking || scrollView.isDecelerating)",
            "past-end=\(Int(max(0, scrollView.contentOffset.y - end).rounded()))", "pulls=\(pulls)",
            "voiceover=\(UIAccessibility.isVoiceOverRunning)", "selected=\(controller.selectedText())", "taps=\(taps)", "opened=\(opened)", "marked=\(marked)",
            "handles=\(handles())",
            // Inside the link of "Row 3 is about Link 3".
            "link=\(["links", "menu"].contains(mode) ? onScreen(TextPosition(itemID: "r3", offset: 18)) ?? "" : "")",
            "focused=\(focused.joined(separator: ","))", "width=\(Int(scrollView.bounds.width))",
            "top=\(controller.savedPlace().map { "\($0.anchorID),\($0.characterOffset ?? -1)" } ?? "")",
        ].joined(separator: ";")
        // Setting it during a scroll would itself cost frames.
        let isMeasured = ["scroll", "photos", "storm"].contains(mode) && scrollView.isDecelerating
        if !isMeasured, state.text != text { state.text = text }
        // Once the label says where VoiceOver is now, as the test reads that next.
        guard hasMovedFocus else { return }
        hasMovedFocus = false
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), .init("org.aquadisplay.focus" as CFString), nil, nil, true)
    }

    /// Whether two items are drawn over each other in what Core Animation shows now.
    private func overlapsOnScreen() -> Bool {
        func items(in layer: CALayer) -> [CALayer] {
            (layer.sublayers ?? []).flatMap {
                NSStringFromClass(type(of: $0)).contains("DisplayItemLayer") ? [$0] : items(in: $0)
            }
        }
        let frames = items(in: scrollView.layer).filter { !$0.isHidden }.map { ($0.presentation() ?? $0).frame }
            .filter { $0.height > 0 }.sorted { $0.minY < $1.minY }
        return zip(frames, frames.dropFirst()).contains { $0.maxY - $1.minY > 0.5 }
    }
}

/// A row of a chat, with two buttons below its text if it ends a reply, or in it.
private struct Message: AccessibleDisplayItem, Equatable {
    let text: TextItem
    let hasButtons: Bool
    /// How many times its real height it says to have until it is laid out.
    var guess: CGFloat = 1
    var id: String { text.id }

    struct Prepared: OverlayPreparedItem {
        let text: any DisplayPreparedItem
        let id: String
        let hasButtons: Bool
        var size: CGSize { CGSize(width: text.size.width, height: text.size.height + (hasButtons ? 32 : 0)) }

        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            text.draw(in: context, clip: clip, displayContext: displayContext)
        }
        func overlaySlots() -> [DisplayOverlaySlot] {
            guard hasButtons else { return (text as? any OverlayPreparedItem)?.overlaySlots() ?? [] }
            return ["Copy", "Fork"].enumerated().map { index, name in
                DisplayOverlaySlot(
                    id: name, reuseIdentifier: "button",
                    frame: CGRect(x: 16 + CGFloat(index) * 32, y: text.size.height, width: 24, height: 24),
                    payload: "\(name) \(id.dropFirst())")
            }
        }
    }

    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        text.accessibilityDescriptor(context: context)
    }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        let size = text.estimatedSize(for: constraint, context: context)
        return CGSize(width: size.width, height: size.height * guess)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        Prepared(text: text.prepare(for: constraint, context: context, previous: nil), id: id, hasButtons: hasButtons)
    }
}

private final class Buttons: DisplayOverlayProvider {
    func makeOverlayView(reuseIdentifier: String) -> UIView { UIButton(type: .system) }
    func configureOverlayView(_ view: UIView, for slot: DisplayOverlaySlot) {
        (view as? UIButton)?.setTitle(String(slot.id.prefix(1)), for: .normal)
        view.accessibilityLabel = slot.payload as? String
    }
}

/// What Core Animation shows now. The list itself may already have moved for the next frame.
@MainActor struct Shown {
    /// Whether a photo in view isn't there yet.
    let blankPhoto: Bool
    /// Whether part of the view has no row, or a row without its text.
    let missesRows: Bool

    init(in scrollView: UIScrollView, isNext: Bool = false) {
        let screen = isNext ? scrollView.layer : scrollView.layer.presentation() ?? scrollView.layer
        func inView(_ kind: String, _ layer: CALayer) -> [(layer: CALayer, frame: CGRect)] {
            (layer.sublayers ?? []).filter { !$0.isHidden }.flatMap { layer -> [(layer: CALayer, frame: CGRect)] in
                guard NSStringFromClass(type(of: layer)).contains(kind) else { return inView(kind, layer) }
                let frame = layer.convert(layer.bounds, to: screen)
                return frame.height > 0 && frame.intersects(screen.bounds) ? [(layer, frame)] : []
            }
        }
        let rows = inView("DisplayItemLayer", screen)
        let photos = inView("DisplayImageLayer", screen)
        blankPhoto = photos.contains { $0.layer.contents == nil }
        let covered = rows.reduce(0) { $0 + $1.frame.intersection(screen.bounds).height }
        let list = rows.first?.layer.superlayer
        let document = list.map { $0.convert($0.bounds, to: screen) } ?? .null
        missesRows =
            covered < screen.bounds.intersection(document).height - 1 || rows.isEmpty
            || rows.contains {
                ($0.layer.sublayers ?? []).isEmpty
                    && $0.frame.insetBy(dx: 0, dy: ListController.rowMargin).intersects(screen.bounds)
            }
            || inView("DisplayBandLayer", screen).contains { $0.layer.contents == nil }
    }
}

/// Scrolls as no finger can while rows change: ever faster and turning around twice a second, then to random places.
/// Then it waits until everything in view is there.
@MainActor final class Storm {
    private static let speeds: [CGFloat] = [3_000, 8_000, 20_000, 60_000]
    private static let phaseDuration = 3.0
    private let scrollView: UIScrollView
    private let controller: DisplayController
    private(set) var began: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var phase = 0
    private var (frames, late, blankPhotos, missingRows, overlapping) = (0, 0, 0, 0, 0)
    private var worst = 0.0
    private(set) var report = ""
    private(set) var isRunning = true

    init(_ scrollView: UIScrollView, _ controller: DisplayController) {
        self.scrollView = scrollView
        self.controller = controller
    }

    static func row(_ index: Int) -> TextItem {
        ListController.row(
            index, String(repeating: "scrolled past café 日本語 مرحبا 👩🏽‍💻 ", count: .random(in: 1...40)))
    }

    func frame(_ link: CADisplayLink, _ shown: Shown, overlaps: Bool) {
        // The first rows come in before it starts.
        if began == 0 {
            guard !shown.blankPhoto, !shown.missesRows else { return }
            (began, last) = (link.timestamp, link.timestamp)
            return
        }
        let gap = link.timestamp - last
        last = link.timestamp
        let end = scrollView.contentSize.height - scrollView.bounds.height
        let isSettling = phase > Self.speeds.count
        if isSettling, shown.blankPhoto || shown.missesRows { return }
        if isSettling {
            report += "settled in \(Int((link.timestamp - began) * 1000)) ms, \(footprint()) MB"
            isRunning = false
            return
        }
        frames += 1
        if gap > 1.5 * link.duration { late += 1 }
        worst = max(worst, gap)
        if shown.blankPhoto { blankPhotos += 1 }
        if shown.missesRows { missingRows += 1 }
        if overlaps { overlapping += 1 }
        if frames.isMultiple(of: 3) {
            // One in or around the view, whose height changes too.
            let rows = controller.items.count / 2
            let row = Int(scrollView.contentOffset.y / scrollView.contentSize.height * CGFloat(rows))
            let changed = min(max(0, row + .random(in: -6...6)), rows - 1)
            controller.updateItems([(2 * changed + 1, Self.row(changed))])
        }
        if phase < Self.speeds.count {
            // Three turns down for each up, so that it also gets somewhere.
            let isUp = Int((link.timestamp - began) * 2) % 4 == 3
            let step = Self.speeds[phase] * gap * (isUp ? -1 : 1)
            scrollView.contentOffset.y = min(max(0, scrollView.contentOffset.y + step), end)
        } else if frames.isMultiple(of: 6) {
            scrollView.contentOffset.y = .random(in: 0...end)
        }
        guard link.timestamp - began > Self.phaseDuration else { return }
        let name = phase < Self.speeds.count ? "\(Int(Self.speeds[phase])) pt/s" : "jumps"
        report +=
            "\(name): \(late) late of \(frames), worst \(Int(worst * 1000)) ms, "
            + "blank photo \(blankPhotos), missing rows \(missingRows), overlaps \(overlapping)|"
        (frames, late, blankPhotos, missingRows, overlapping, worst) = (0, 0, 0, 0, 0, 0)
        phase += 1
        began = link.timestamp
    }

    private func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                _ = task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return Int(info.phys_footprint >> 20)
    }
}

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication, configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        window = Window(windowScene: scene)
        let mode = UserDefaults.standard.string(forKey: "mode") ?? "plain"
        window?.rootViewController = ["text", "apple"].contains(mode) ? TextController(mode: mode) : ListController(mode: mode)
        window?.makeKeyAndVisible()
    }
}
