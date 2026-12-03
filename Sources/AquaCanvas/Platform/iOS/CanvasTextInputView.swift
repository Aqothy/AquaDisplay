#if os(iOS)
    import UIKit

    final class CanvasTextPosition: UITextPosition {
        let position: TextPosition

        init(_ position: TextPosition) {
            self.position = position
        }
    }

    final class CanvasTextRange: UITextRange {
        let from: CanvasTextPosition
        let to: CanvasTextPosition

        init(from: TextPosition, to: TextPosition) {
            self.from = CanvasTextPosition(from)
            self.to = CanvasTextPosition(to)
        }

        override var start: UITextPosition { from }
        override var end: UITextPosition { to }
        override var isEmpty: Bool { from.position == to.position }
    }

    final class CanvasSelectionRect: UITextSelectionRect {
        private let frame: CGRect
        private let isStart: Bool
        private let isEnd: Bool

        init(_ frame: CGRect, isStart: Bool, isEnd: Bool) {
            self.frame = frame
            self.isStart = isStart
            self.isEnd = isEnd
        }

        override var rect: CGRect { frame }
        override var writingDirection: NSWritingDirection { .natural }
        override var containsStart: Bool { isStart }
        override var containsEnd: Bool { isEnd }
        override var isVertical: Bool { false }
    }

    final class CanvasAccessibilityRow: UIAccessibilityElement {
        var onActivate: (() -> Void)?

        override func accessibilityActivate() -> Bool {
            guard let onActivate else { return false }
            onActivate()
            return true
        }
    }

    public final class CanvasTextInputView: UIView, UITextInput {
        weak var controller: CanvasController?
        var columnX: () -> CGFloat = { 0 }
        var scrollX: (String) -> CGFloat = { _ in 0 }
        var menuActions: ((CanvasSelectionContext) -> [CanvasMenuAction])?
        var onTapItem: ((String, CGPoint) -> Bool)?

        private(set) var isApplyingSystemSelection = false
        var itemElements: [String: CanvasAccessibilityRow] = [:]

        public weak var inputDelegate: (any UITextInputDelegate)?
        private lazy var baseTokenizer = UITextInputStringTokenizer(textInput: self)
        public var tokenizer: any UITextInputTokenizer { self }
        // Zero-size inputView prevents UIKeyboardSceneDelegate XPC negotiation when selecting non-editable text.
        private let emptyInputView = UIView(frame: .zero)

        public override var inputView: UIView? { emptyInputView }
        public override var canBecomeFirstResponder: Bool { true }
        public var isEditable: Bool { false }

        public override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil, controller?.selection != nil {
                controller?.setSelection(nil)
            }
        }

        func selectionGeometryDidChange() {
            inputDelegate?.selectionWillChange(self)
            inputDelegate?.selectionDidChange(self)
        }

        private func position(_ position: UITextPosition) -> TextPosition? {
            (position as? CanvasTextPosition)?.position
        }

        private var emptyPosition: TextPosition { TextPosition(itemID: "", offset: 0) }

        public var beginningOfDocument: UITextPosition {
            CanvasTextPosition(controller?.firstTextPosition ?? emptyPosition)
        }

        public var endOfDocument: UITextPosition {
            CanvasTextPosition(controller?.lastTextPosition ?? emptyPosition)
        }

        public func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition)
            -> UITextRange?
        {
            guard let from = position(fromPosition), let to = position(toPosition) else {
                return nil
            }
            return range(from, to)
        }

        private func range(_ a: TextPosition, _ b: TextPosition) -> CanvasTextRange {
            controller?.isBefore(b, a) == true
                ? CanvasTextRange(from: b, to: a) : CanvasTextRange(from: a, to: b)
        }

        public func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
            guard let start = self.position(position),
                let moved = controller?.position(from: start, offset: offset)
            else { return nil }
            return CanvasTextPosition(moved)
        }

        public func position(
            from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int
        ) -> UITextPosition? {
            switch direction {
            case .left:
                return self.position(from: position, offset: -offset)
            case .right:
                return self.position(from: position, offset: offset)
            case .up:
                guard let start = self.position(position) else { return nil }
                return controller?.positionVertically(
                    from: start, lineOffset: -offset, columnX: columnX(), scrollX: scrollX
                ).map(CanvasTextPosition.init)
            case .down:
                guard let start = self.position(position) else { return nil }
                return controller?.positionVertically(
                    from: start, lineOffset: offset, columnX: columnX(), scrollX: scrollX
                ).map(CanvasTextPosition.init)
            @unknown default:
                return self.position(from: position, offset: offset)
            }
        }

        public func compare(_ position: UITextPosition, to other: UITextPosition)
            -> ComparisonResult
        {
            guard let a = self.position(position), let b = self.position(other), a != b,
                let before = controller?.isBefore(a, b)
            else { return .orderedSame }
            return before ? .orderedAscending : .orderedDescending
        }

        public func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
            guard let a = position(from), let b = position(toPosition) else { return 0 }
            return controller?.offset(from: a, to: b) ?? 0
        }

        public func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection)
            -> UITextPosition?
        {
            switch direction {
            case .left, .up: range.start
            default: range.end
            }
        }

        public func characterRange(
            byExtending position: UITextPosition, in direction: UITextLayoutDirection
        ) -> UITextRange? {
            guard let start = self.position(position), let controller else { return nil }
            let target: TextPosition? =
                switch direction {
                case .left: controller.paragraphRange(around: start)?.anchor
                case .right: controller.paragraphRange(around: start)?.focus
                case .up: controller.firstTextPosition
                case .down: controller.lastTextPosition
                @unknown default: nil
                }
            return target.map { range(start, $0) }
        }

        public func text(in range: UITextRange) -> String? {
            guard let range = range as? CanvasTextRange else { return nil }
            return controller?.text(from: range.from.position, to: range.to.position)
        }

        public var selectedTextRange: UITextRange? {
            get {
                guard let selection = controller?.selection else { return nil }
                return range(selection.anchor, selection.focus)
            }
            set {
                isApplyingSystemSelection = true
                defer { isApplyingSystemSelection = false }
                guard let range = newValue as? CanvasTextRange, !range.isEmpty else {
                    controller?.setSelection(nil)
                    return
                }
                controller?.setSelection(
                    CanvasSelection(anchor: range.from.position, focus: range.to.position))
            }
        }

        public var hasText: Bool { controller?.firstTextPosition != nil }

        public func firstRect(for range: UITextRange) -> CGRect {
            guard let range = range as? CanvasTextRange, let controller else { return .null }
            return controller.columnSelectionRects(
                from: range.from.position, to: range.to.position, columnX: columnX(),
                scrollX: scrollX
            ).first?.rect
                ?? controller.caretRect(
                    for: range.from.position, columnX: columnX(), scrollX: scrollX)
                ?? .null
        }

        public func caretRect(for position: UITextPosition) -> CGRect {
            guard let position = self.position(position) else { return .null }
            return controller?.caretRect(for: position, columnX: columnX(), scrollX: scrollX)
                ?? .null
        }

        public func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
            guard let range = range as? CanvasTextRange, let controller else { return [] }
            let items = controller.columnSelectionRects(
                from: range.from.position, to: range.to.position, columnX: columnX(),
                scrollX: scrollX)
            return items.map { CanvasSelectionRect($0.rect, isStart: $0.isStart, isEnd: $0.isEnd) }
        }

        public func closestPosition(to point: CGPoint) -> UITextPosition? {
            controller?.textPosition(atDocumentPoint: point, columnX: columnX(), scrollX: scrollX)
                .map(CanvasTextPosition.init)
        }

        public func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition?
        {
            guard let closest = closestPosition(to: point) else { return nil }
            if compare(closest, to: range.start) == .orderedAscending { return range.start }
            if compare(closest, to: range.end) == .orderedDescending { return range.end }
            return closest
        }

        public func characterRange(at point: CGPoint) -> UITextRange? {
            guard
                let start = controller?.textPosition(
                    atDocumentPoint: point, columnX: columnX(), scrollX: scrollX),
                let cluster = controller?.characterRange(around: start)
            else { return nil }
            return CanvasTextRange(from: cluster.anchor, to: cluster.focus)
        }

        public override func copy(_ sender: Any?) {
            let text = controller?.selectedText() ?? ""
            guard !text.isEmpty else { return }
            UIPasteboard.general.string = text
        }

        public override func selectAll(_ sender: Any?) {
            controller?.selectCurrentGroup()
        }

        public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            switch action {
            case #selector(copy(_:)): controller?.hasValidSelection == true
            case #selector(selectAll(_:)): hasText
            default: false
            }
        }

        public func editMenu(for textRange: UITextRange, suggestedActions: [UIMenuElement])
            -> UIMenu?
        {
            guard let provider = menuActions, let context = controller?.selectionContext() else {
                return UIMenu(children: suggestedActions)
            }
            let custom = provider(context)
            guard !custom.isEmpty else { return UIMenu(children: suggestedActions) }
            let uiActions = custom.map { action in
                UIAction(
                    title: action.title,
                    image: action.systemImage.flatMap { UIImage(systemName: $0) }
                ) { _ in
                    action.action()
                }
            }
            // Place custom actions immediately after .standardEdit so they stay inline instead of behind overflow.
            let standardEdit = suggestedActions.filter {
                ($0 as? UIMenu)?.identifier == .standardEdit
            }
            let otherSuggested = suggestedActions.filter {
                ($0 as? UIMenu)?.identifier != .standardEdit
            }
            return UIMenu(children: standardEdit + uiActions + otherSuggested)
        }

        public var markedTextRange: UITextRange? { nil }
        public var markedTextStyle: [NSAttributedString.Key: Any]? {
            get { nil }
            set { _ = newValue }
        }

        public func setMarkedText(_ markedText: String?, selectedRange: NSRange) {}
        public func unmarkText() {}
        public func replace(_ range: UITextRange, withText text: String) {}
        public func insertText(_ text: String) {}
        public func deleteBackward() {}

        public func baseWritingDirection(
            for position: UITextPosition, in direction: UITextStorageDirection
        ) -> NSWritingDirection { .natural }

        public func setBaseWritingDirection(
            _ writingDirection: NSWritingDirection, for range: UITextRange
        ) {}
    }

    extension CanvasTextInputView: UITextInteractionDelegate {
        public func interactionShouldBegin(_ interaction: UITextInteraction, at point: CGPoint)
            -> Bool
        {
            hasText
        }

        public func interactionWillBegin(_ interaction: UITextInteraction) {
            if !isFirstResponder { _ = becomeFirstResponder() }
        }
    }

    // Clamp word and sentence tokenization to the current item or table cell so double-tap does not bleed across items.
    extension CanvasTextInputView: UITextInputTokenizer {
        private func isBackward(_ direction: UITextDirection) -> Bool {
            direction == .storage(.backward) || direction == .layout(.left)
                || direction == .layout(.up)
        }

        public func rangeEnclosingPosition(
            _ position: UITextPosition, with granularity: UITextGranularity,
            inDirection direction: UITextDirection
        ) -> UITextRange? {
            guard granularity == .word || granularity == .sentence else {
                return baseTokenizer.rangeEnclosingPosition(
                    position, with: granularity, inDirection: direction)
            }
            guard
                let raw = baseTokenizer.rangeEnclosingPosition(
                    position, with: granularity, inDirection: direction),
                let rawRange = raw as? CanvasTextRange,
                let anchor = self.position(position),
                let controller,
                let bounds = controller.tokenBoundaryRange(for: anchor)
            else { return nil }
            let boundStart = TextPosition(itemID: anchor.itemID, offset: bounds.lowerBound)
            let boundEnd = TextPosition(itemID: anchor.itemID, offset: bounds.upperBound)
            let clampedStart =
                controller.isBefore(rawRange.from.position, boundStart) == true
                ? boundStart : rawRange.from.position
            let clampedEnd =
                controller.isBefore(boundEnd, rawRange.to.position) == true
                ? boundEnd : rawRange.to.position
            guard controller.isBefore(clampedStart, clampedEnd) == true else { return nil }
            return CanvasTextRange(from: clampedStart, to: clampedEnd)
        }

        public func isPosition(
            _ position: UITextPosition, atBoundary granularity: UITextGranularity,
            inDirection direction: UITextDirection
        ) -> Bool {
            if granularity == .word || granularity == .sentence,
                let pos = self.position(position),
                let bounds = controller?.tokenBoundaryRange(for: pos)
            {
                let atEdge =
                    isBackward(direction)
                    ? pos.offset == bounds.lowerBound : pos.offset == bounds.upperBound
                if atEdge { return true }
            }
            return baseTokenizer.isPosition(
                position, atBoundary: granularity, inDirection: direction)
        }

        public func position(
            from position: UITextPosition, toBoundary granularity: UITextGranularity,
            inDirection direction: UITextDirection
        ) -> UITextPosition? {
            guard granularity == .word || granularity == .sentence else {
                return baseTokenizer.position(
                    from: position, toBoundary: granularity, inDirection: direction)
            }
            guard let startPos = self.position(position),
                let bounds = controller?.tokenBoundaryRange(for: startPos)
            else { return nil }
            let backward = isBackward(direction)
            let edge = backward ? bounds.lowerBound : bounds.upperBound
            if startPos.offset == edge { return nil }
            guard
                let moved = baseTokenizer.position(
                    from: position, toBoundary: granularity, inDirection: direction),
                let movedPos = self.position(moved)
            else { return nil }
            if movedPos.itemID != startPos.itemID || movedPos.offset < bounds.lowerBound
                || movedPos.offset > bounds.upperBound
            {
                return CanvasTextPosition(TextPosition(itemID: startPos.itemID, offset: edge))
            }
            return moved
        }

        public func isPosition(
            _ position: UITextPosition, withinTextUnit granularity: UITextGranularity,
            inDirection direction: UITextDirection
        ) -> Bool {
            if granularity == .word || granularity == .sentence,
                let pos = self.position(position),
                let bounds = controller?.tokenBoundaryRange(for: pos)
            {
                if isBackward(direction), pos.offset == bounds.lowerBound { return false }
                if !isBackward(direction), pos.offset == bounds.upperBound { return false }
            }
            return baseTokenizer.isPosition(
                position, withinTextUnit: granularity, inDirection: direction)
        }
    }

    extension CanvasTextInputView {
        public override var accessibilityElements: [Any]? {
            get { accessibleItemElements() }
            set {}
        }

        private func accessibleItemElements() -> [Any] {
            guard let controller, let scrollView = superview as? UIScrollView else { return [] }
            let visible = CGRect(origin: scrollView.contentOffset, size: scrollView.bounds.size)
            let items = controller.accessibleItems(
                minY: visible.minY - visible.height, maxY: visible.maxY + visible.height,
                columnX: columnX())
            var ordered: [(y: CGFloat, element: Any)] = []
            var kept: [String: CanvasAccessibilityRow] = [:]
            for item in items {
                let element =
                    itemElements[item.id] ?? CanvasAccessibilityRow(accessibilityContainer: self)
                element.accessibilityFrameInContainerSpace = item.frame
                element.accessibilityLabel = item.label
                switch item.role {
                case .disclosure(let isExpanded):
                    element.accessibilityTraits = .button
                    element.accessibilityValue = isExpanded ? "Expanded" : "Collapsed"
                    element.onActivate = { [weak self] in _ = self?.onTapItem?(item.id, .zero) }
                case .staticText:
                    element.accessibilityTraits = .staticText
                    element.accessibilityValue = nil
                    element.onActivate = nil
                }
                kept[item.id] = element
                ordered.append((item.frame.minY, element))
            }
            itemElements = kept
            for view in subviews where !view.isHidden && view is UIControl {
                ordered.append((view.frame.minY, view))
            }
            return ordered.sorted { $0.y < $1.y }.map(\.element)
        }
    }
#endif
