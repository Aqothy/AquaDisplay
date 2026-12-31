import AquaDisplay
import AquaText
import UIKit

/// One text, in a list or in Apple's own text view, for a test that touches both in the same way.
final class TextController: UIViewController {
    private static let text = (0..<60).map { index in
        "Row \(index) " + String(repeating: "lorem ipsum dolor sit amet, ", count: 2 + index * 7 % 11)
    }.joined(separator: "\n")
    private let mode: String
    private let controller = DisplayController()
    private lazy var list = DisplayScrollView(controller: controller)
    private let apple = UITextView()
    private var scrollView: UIScrollView { mode == "apple" ? apple : list }
    private let state = UILabel(frame: CGRect(x: 0, y: 60, width: 4, height: 4))
    private var link: CADisplayLink?
    private var top: CGFloat = 0
    private var lastScroll: CFTimeInterval = 0

    init(mode: String) {
        self.mode = mode
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        // Its lines are 21 points high in both, as a list rounds up.
        let font = UIFont.systemFont(ofSize: 17.597)
        controller.setItems([
            TextItem(id: "text", styledText: StyledText(Self.text, font: TextFont(font: font)), insets: DisplayEdgeInsets(horizontal: 16))
        ])
        apple.text = Self.text
        apple.font = font
        apple.isEditable = false
        apple.textDragInteraction?.isEnabled = false
        apple.textContainer.lineFragmentPadding = 0
        apple.textContainerInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.frame = view.bounds
        view.addSubview(scrollView)
        state.accessibilityIdentifier = "state"
        state.font = .systemFont(ofSize: 1)
        state.alpha = 0.02
        view.addSubview(state)
        link = CADisplayLink(target: self, selector: #selector(frame))
        link?.add(to: .main, forMode: .common)
    }

    private var selected: Range<Int> {
        if mode == "apple" { return apple.selectedRange.lowerBound..<apple.selectedRange.upperBound }
        guard let selection = controller.selection else { return 0..<0 }
        let ends = [selection.anchor.offset, selection.focus.offset]
        return (ends.min() ?? 0)..<(ends.max() ?? 0)
    }

    /// The middle of the caret on the screen.
    private func place(_ offset: Int) -> CGPoint {
        let caret =
            mode == "apple"
            ? apple.position(from: apple.beginningOfDocument, offset: offset).map(apple.caretRect) ?? .null
            : controller.caretRect(for: TextPosition(itemID: "text", offset: offset)) ?? .null
        return CGPoint(x: caret.midX, y: caret.midY - scrollView.contentOffset.y)
    }

    @objc private func frame(_ link: CADisplayLink) {
        if scrollView.contentOffset.y != top { (top, lastScroll) = (scrollView.contentOffset.y, link.timestamp) }
        // UIKit takes a touch right after a tap for a second one, and brings the menu back up to a second after scrolling.
        let isQuiet = !scrollView.isTracking && link.timestamp - Window.lastTouch > 0.5 && link.timestamp - lastScroll > 1
        guard isQuiet else { return state.text = "ready=;" }
        let ends = selected.isEmpty ? [] : [selected.lowerBound, selected.upperBound]
        let places = stride(from: 5, to: Self.text.utf16.count, by: 37).map(place)
            .filter { view.bounds.insetBy(dx: 40, dy: 200).contains($0) }
        func list(_ points: [CGPoint]) -> String { points.map { "\(Int($0.x)),\(Int($0.y))" }.joined(separator: ",") }
        let text =
            "ready=true;selected=\(ends.map(String.init).joined(separator: ","));top=\(Int(top.rounded()));"
            + "handles=\(list(ends.map(place)));places=\(list(places))"
        if state.text != text { state.text = text }
    }
}

final class Window: UIWindow {
    static var lastTouch: CFTimeInterval = 0

    override func sendEvent(_ event: UIEvent) {
        Self.lastTouch = CACurrentMediaTime()
        super.sendEvent(event)
    }
}
