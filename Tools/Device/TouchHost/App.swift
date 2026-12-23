import AquaDisplay
import AquaText
import UIKit

/// A list for the UI tests to touch. A button for each mode shows a new list, to which that mode's change
/// happens meanwhile, and a label tells the tests what the reader sees.
final class ListController: UIViewController {
    static let modes = ["plain", "rest", "drag", "stream", "scroll", "voiceover"]
    private let mode: String
    private lazy var controller = DisplayController(
        configuration: DisplayConfiguration(scrollBehavior: mode == "stream" ? .bottomPinned : .default))
    private lazy var scrollView = DisplayScrollView(controller: controller)
    private let state = UILabel(frame: CGRect(x: 0, y: 60, width: 4, height: 4))
    private var hasShrunk = false
    private var streamed = 0
    private var overlaps = 0
    private var focused: [String] = []
    private var lateFrames = 0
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
        // VoiceOver takes seconds per row, so few fill the screen.
        let words = mode == "voiceover" ? 60 : 3
        controller.setItems(
            (0..<(mode == "scroll" ? 2_000 : 80)).map {
                row($0, String(repeating: "lorem ipsum ", count: words + $0 % 9))
            })
        controller.onDidShow = { [weak self] in
            guard let self, ["rest", "drag"].contains(mode) else { return }
            controller.jumpToEnd(animated: false)
        }
        for (index, name) in Self.modes.enumerated() {
            let button = UIButton(frame: CGRect(x: 40 + index * 50, y: 50, width: 44, height: 20))
            button.accessibilityIdentifier = name
            button.isAccessibilityElement = mode != "voiceover"
            button.addAction(
                UIAction { [weak self] _ in
                    self?.link?.invalidate()
                    self?.view.window?.rootViewController = ListController(mode: name)
                }, for: .touchUpInside)
            view.addSubview(button)
        }
        link = CADisplayLink(target: self, selector: #selector(frame))
        link?.add(to: .main, forMode: .common)
        NotificationCenter.default.addObserver(
            self, selector: #selector(focusMoved), name: UIAccessibility.elementFocusedNotification, object: nil)
    }

    private func row(_ index: Int, _ text: String) -> TextItem {
        TextItem(id: "r\(index)", text: "Row \(index) \(text)", insets: DisplayEdgeInsets(horizontal: 16, vertical: 6))
    }

    @objc private func focusMoved(_ note: Notification) {
        let element = note.userInfo?[UIAccessibility.focusedElementUserInfoKey] as? NSObject
        guard let label = element?.accessibilityLabel else { return }  // Focus leaves an element first.
        focused.append(label.split(separator: " ").prefix(2).joined(separator: " "))
    }

    @objc private func frame(_ link: CADisplayLink) {
        if lastFrame > 0, scrollView.isDecelerating || scrollView.isDragging,
            link.timestamp - lastFrame > 1.5 * link.duration { lateFrames += 1 }
        lastFrame = link.timestamp
        let count = controller.items.count
        let shrinksNow = mode == "rest" && scrollView.isTracking || mode == "drag" && scrollView.isDragging
        if shrinksNow, !hasShrunk {
            hasShrunk = true
            controller.replaceItems((count - 12)..<count, with: [])
        }
        if mode == "stream", streamed < 300 {
            streamed += 1
            controller.replaceItems(79..<count, with: [row(79, String(repeating: "streamed words ", count: streamed))])
        }
        if overlapsOnScreen() { overlaps += 1 }
        let inset = scrollView.adjustedContentInset
        let end = max(-inset.top, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
        let text = [
            "ready=\(controller.isAwaitingInitialAlignment ? "" : mode)", "shrunk=\(hasShrunk)", "streamed=\(streamed)",
            "overlaps=\(overlaps)", "following=\(controller.isFollowing)", "late=\(lateFrames)",
            "moving=\(scrollView.isTracking || scrollView.isDecelerating)",
            "past-end=\(Int(max(0, scrollView.contentOffset.y - end).rounded()))",
            "voiceover=\(UIAccessibility.isVoiceOverRunning)", "selected=\(controller.selectedText())",
            "focused=\(focused.joined(separator: ","))",
        ].joined(separator: ";")
        // Setting it during a scroll would itself cost frames.
        if mode != "scroll" || !scrollView.isDecelerating, state.text != text { state.text = text }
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
        window = UIWindow(windowScene: scene)
        window?.rootViewController = ListController(mode: "plain")
        window?.makeKeyAndVisible()
    }
}
