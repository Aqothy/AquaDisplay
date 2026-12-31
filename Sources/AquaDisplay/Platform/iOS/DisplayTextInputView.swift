#if os(iOS)
    import UIKit

    final class DisplayTextPosition: UITextPosition {
        let position: TextPosition
        /// Where a line wraps, its end has the offset at which the next one starts. As in `UITextView`, a position under
        /// a finger is on the line that the finger is on, and others are on the next.
        let isLineEnd: Bool

        init(_ position: TextPosition, isLineEnd: Bool = false) {
            self.position = position
            self.isLineEnd = isLineEnd
        }
    }

    final class DisplayTextRange: UITextRange {
        let from: DisplayTextPosition
        let to: DisplayTextPosition

        init(from: TextPosition, to: TextPosition) {
            self.from = DisplayTextPosition(from)
            self.to = DisplayTextPosition(to)
        }

        override var start: UITextPosition { from }
        override var end: UITextPosition { to }
        override var isEmpty: Bool { from.position == to.position }
    }

    final class DisplaySelectionRect: UITextSelectionRect {
        private let band: SelectionBand

        init(_ band: SelectionBand) { self.band = band }

        override var rect: CGRect { band.rect }
        /// Says which side of it the handles are on.
        override var writingDirection: NSWritingDirection { band.isRightToLeft ? .rightToLeft : .leftToRight }
        override var containsStart: Bool { band.isStart }
        override var containsEnd: Bool { band.isEnd }
        override var isVertical: Bool { false }
    }

    final class DisplayAccessibilityRow: UIAccessibilityElement {
        var onActivate: (() -> Void)?
        var links: [DisplayAccessibilityRow] = []
        /// Of a link.
        var url: URL?

        override func accessibilityActivate() -> Bool {
            guard let onActivate else { return false }
            onActivate()
            return true
        }
    }

    final class DisplayTextInputView: UIView, UITextInput {
        weak var controller: DisplayController?
        weak var overlaysView: UIView?
        var scrollX: (String) -> CGFloat = { _ in 0 }
        var menuActions: ((DisplaySelectionContext) -> [DisplayMenuAction])?
        var onTapItem: ((String, CGPoint) -> Bool)?
        var onOpenLink: ((URL, CGPoint) -> Void)?

        private(set) var isApplyingSystemSelection = false
        var itemElements: [String: DisplayAccessibilityRow] = [:]
        private var cachedAccessibilityElements: [Any]?
        var onAccessibleElementsChange = { UIAccessibility.post(notification: .layoutChanged, argument: nil) }

        /// The link that VoiceOver is on.
        private weak var voiceOverLink: DisplayAccessibilityRow?

        /// VoiceOver may keep the rows and overlays it was given until it is told that there are others. It then stops at
        /// the last row, and skips the buttons of rows that came near the view later.
        func invalidateAccessibilityElements() {
            guard let given = cachedAccessibilityElements as NSArray? else { return }
            let elements = accessibleItemElements()
            cachedAccessibilityElements = elements
            guard !given.isEqual(to: elements) else { return }
            cachedAccessibilityElements = nil
            onAccessibleElementsChange()
        }

        @objc func voiceOverMoved(_ note: Notification) {
            // It leaves one element before it is on the next.
            guard let element = note.userInfo?[UIAccessibility.focusedElementUserInfoKey] as? NSObject else { return }
            voiceOverLink = (element as? DisplayAccessibilityRow).flatMap { $0.url == nil ? nil : $0 }
        }

        weak var inputDelegate: (any UITextInputDelegate)?
        private lazy var baseTokenizer = UITextInputStringTokenizer(textInput: self)
        var tokenizer: any UITextInputTokenizer { self }
        // Zero-size inputView prevents UIKeyboardSceneDelegate XPC negotiation when selecting non-editable text.
        private let emptyInputView = UIView(frame: .zero)

        override var inputView: UIView? { emptyInputView }
        override var canBecomeFirstResponder: Bool { true }
        var isEditable: Bool { false }
        /// UIKit takes any other first responder for one that is being edited, and a long press near its selection then
        /// places a cursor.
        @objc var isEditing: Bool { false }

        override func willMove(toWindow newWindow: UIWindow?) {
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
            (position as? DisplayTextPosition)?.position
        }

        private var emptyPosition: TextPosition { TextPosition(itemID: "", offset: 0) }

        var beginningOfDocument: UITextPosition {
            DisplayTextPosition(controller?.firstTextPosition ?? emptyPosition)
        }

        var endOfDocument: UITextPosition {
            DisplayTextPosition(controller?.lastTextPosition ?? emptyPosition)
        }

        func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition)
            -> UITextRange?
        {
            guard let from = position(fromPosition), let to = position(toPosition) else {
                return nil
            }
            return range(from, to)
        }

        private func range(_ a: TextPosition, _ b: TextPosition) -> DisplayTextRange {
            controller?.isBefore(b, a) == true
                ? DisplayTextRange(from: b, to: a) : DisplayTextRange(from: a, to: b)
        }

        func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
            guard let start = self.position(position),
                let moved = controller?.position(from: start, offset: offset)
            else { return nil }
            return DisplayTextPosition(moved)
        }

        func position(
            from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int
        ) -> UITextPosition? {
            switch direction {
            case .left, .right:
                let isBackward = storageDirection(of: .layout(direction), at: position) == .storage(.backward)
                return self.position(from: position, offset: isBackward ? -offset : offset)
            case .up, .down:
                guard let start = self.position(position) else { return nil }
                return controller?.positionVertically(
                    from: start, lineOffset: direction == .up ? -offset : offset, scrollX: scrollX
                ).map { DisplayTextPosition($0) }
            @unknown default:
                return self.position(from: position, offset: offset)
            }
        }

        func compare(_ position: UITextPosition, to other: UITextPosition)
            -> ComparisonResult
        {
            guard let a = self.position(position), let b = self.position(other), a != b,
                let before = controller?.isBefore(a, b)
            else { return .orderedSame }
            return before ? .orderedAscending : .orderedDescending
        }

        func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
            guard let a = position(from), let b = position(toPosition) else { return 0 }
            return controller?.offset(from: a, to: b) ?? 0
        }

        func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection)
            -> UITextPosition?
        {
            switch direction {
            case .left, .up: range.start
            default: range.end
            }
        }

        func characterRange(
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

        func text(in range: UITextRange) -> String? {
            guard let range = range as? DisplayTextRange else { return nil }
            return controller?.text(from: range.from.position, to: range.to.position)
        }

        var selectedTextRange: UITextRange? {
            get {
                guard let selection = controller?.selection else { return nil }
                return range(selection.anchor, selection.focus)
            }
            set {
                isApplyingSystemSelection = true
                defer { isApplyingSystemSelection = false }
                guard let range = newValue as? DisplayTextRange, !range.isEmpty else {
                    controller?.setSelection(nil)
                    return
                }
                controller?.setSelection(
                    DisplaySelection(anchor: range.from.position, focus: range.to.position))
            }
        }

        var hasText: Bool { controller?.firstTextPosition != nil }

        func firstRect(for range: UITextRange) -> CGRect {
            guard let range = range as? DisplayTextRange, let controller else { return .null }
            return controller.columnSelectionRects(
                from: range.from.position, to: range.to.position, scrollX: scrollX, firstOnly: true
            ).first?.rect
                ?? controller.caretRect(for: range.from.position, scrollX: scrollX)
                ?? .null
        }

        func caretRect(for position: UITextPosition) -> CGRect {
            guard let position = position as? DisplayTextPosition else { return .null }
            return controller?.caretRect(for: position.position, isLineEnd: position.isLineEnd, scrollX: scrollX) ?? .null
        }

        func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
            guard let range = range as? DisplayTextRange, let controller else { return [] }
            return controller.columnSelectionRects(from: range.from.position, to: range.to.position, scrollX: scrollX)
                .map(DisplaySelectionRect.init)
        }

        func closestPosition(to point: CGPoint) -> UITextPosition? {
            guard let controller, let position = controller.textPosition(atDocumentPoint: point, scrollX: scrollX) else { return nil }
            let caret = controller.caretRect(for: position, scrollX: scrollX)
            return DisplayTextPosition(position, isLineEnd: caret.map { point.y < $0.minY } ?? false)
        }

        func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
            guard let closest = closestPosition(to: point) else { return nil }
            if compare(closest, to: range.start) == .orderedAscending { return range.start }
            if compare(closest, to: range.end) == .orderedDescending { return range.end }
            return closest
        }

        func characterRange(at point: CGPoint) -> UITextRange? {
            guard let controller, let position = controller.characterPosition(atDocumentPoint: point, scrollX: scrollX),
                let cluster = controller.characterRange(around: position)
            else { return nil }
            return DisplayTextRange(from: cluster.anchor, to: cluster.focus)
        }

        override func copy(_ sender: Any?) {
            let text = controller?.selectedText() ?? ""
            guard !text.isEmpty else { return }
            UIPasteboard.general.string = text
        }

        override func selectAll(_ sender: Any?) {
            controller?.selectCurrentGroup()
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            switch action {
            case #selector(copy(_:)): controller?.hasNonEmptySelection == true
            case #selector(selectAll(_:)): hasText
            // Look Up, Translate, and Share, which UIKit does itself.
            default: super.canPerformAction(action, withSender: sender)
            }
        }

        func editMenu(for textRange: UITextRange, suggestedActions: [UIMenuElement])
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

        var markedTextRange: UITextRange? { nil }
        var markedTextStyle: [NSAttributedString.Key: Any]? {
            get { nil }
            set { _ = newValue }
        }

        func setMarkedText(_ markedText: String?, selectedRange: NSRange) {}
        func unmarkText() {}
        func replace(_ range: UITextRange, withText text: String) {}
        func insertText(_ text: String) {}
        func deleteBackward() {}

        func baseWritingDirection(
            for position: UITextPosition, in direction: UITextStorageDirection
        ) -> NSWritingDirection { .natural }

        func setBaseWritingDirection(
            _ writingDirection: NSWritingDirection, for range: UITextRange
        ) {}
    }

    extension DisplayTextInputView: UITextInteractionDelegate {
        func interactionShouldBegin(_ interaction: UITextInteraction, at point: CGPoint)
            -> Bool
        {
            hasText
        }

        func interactionWillBegin(_ interaction: UITextInteraction) {
            if !isFirstResponder { _ = becomeFirstResponder() }
        }
    }

    // Clamp word and sentence tokenization to the current item or cell so double-tap does not bleed across items.
    extension DisplayTextInputView: UITextInputTokenizer {
        /// Left and right as backward and forward, by the direction of the paragraph at `position`.
        private func storageDirection(of direction: UITextDirection, at position: UITextPosition) -> UITextDirection {
            guard direction == .layout(.left) || direction == .layout(.right) else { return direction }
            let isRightToLeft = self.position(position).flatMap { controller?.isRightToLeft(at: $0) } ?? false
            return .storage((direction == .layout(.left)) == isRightToLeft ? .forward : .backward)
        }

        private func isBackward(_ direction: UITextDirection) -> Bool {
            direction == .storage(.backward) || direction == .layout(.up)
        }

        func rangeEnclosingPosition(
            _ position: UITextPosition, with granularity: UITextGranularity,
            inDirection direction: UITextDirection
        ) -> UITextRange? {
            let direction = storageDirection(of: direction, at: position)
            guard granularity == .word || granularity == .sentence else {
                return baseTokenizer.rangeEnclosingPosition(
                    position, with: granularity, inDirection: direction)
            }
            guard
                let raw = baseTokenizer.rangeEnclosingPosition(
                    position, with: granularity, inDirection: direction),
                let rawRange = raw as? DisplayTextRange,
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
            return DisplayTextRange(from: clampedStart, to: clampedEnd)
        }

        func isPosition(
            _ position: UITextPosition, atBoundary granularity: UITextGranularity,
            inDirection direction: UITextDirection
        ) -> Bool {
            let direction = storageDirection(of: direction, at: position)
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

        func position(
            from position: UITextPosition, toBoundary granularity: UITextGranularity,
            inDirection direction: UITextDirection
        ) -> UITextPosition? {
            let direction = storageDirection(of: direction, at: position)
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
                return DisplayTextPosition(TextPosition(itemID: startPos.itemID, offset: edge))
            }
            return moved
        }

        func isPosition(
            _ position: UITextPosition, withinTextUnit granularity: UITextGranularity,
            inDirection direction: UITextDirection
        ) -> Bool {
            let direction = storageDirection(of: direction, at: position)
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

    extension DisplayTextInputView {
        /// While VoiceOver runs, UIKit makes a view that takes text input one element, which hides the
        /// items in it.
        override var isAccessibilityElement: Bool {
            get { false }
            set {}
        }

        /// As in Apple's text views, only the rotor goes to links. But VoiceOver goes back to a link's row if it doesn't
        /// find the link that it is on.
        override var accessibilityElements: [Any]? {
            get {
                var elements = rowsAndOverlays
                if let link = voiceOverLink,
                    let row = elements.firstIndex(where: { element in
                        (element as? DisplayAccessibilityRow)?.links.contains { $0 === link } == true
                    })
                { elements.insert(link, at: row + 1) }
                return elements
            }
            set {}
        }

        private var rowsAndOverlays: [Any] {
            let elements = cachedAccessibilityElements ?? accessibleItemElements()
            cachedAccessibilityElements = elements
            return elements
        }

        /// VoiceOver's rotor for links, which UIKit gives a label and a text view that have some.
        override var accessibilityCustomRotors: [UIAccessibilityCustomRotor]? {
            get {
                let rows = rowsAndOverlays.lazy.compactMap { $0 as? DisplayAccessibilityRow }
                guard rows.contains(where: { !$0.links.isEmpty }) else { return nil }
                return [
                    UIAccessibilityCustomRotor(systemType: .link) { [weak self] search in
                        self?.link(after: search.currentItem.targetElement, search.searchDirection)
                            .map { UIAccessibilityCustomRotorItemResult(targetElement: $0, targetRange: nil) }
                    }
                ]
            }
            set {}
        }

        /// From the row or link that VoiceOver is on, or from a button, the next or previous link.
        private func link(
            after current: (any NSObjectProtocol)?, _ direction: UIAccessibilityCustomRotor.Direction
        ) -> NSObject? {
            let elements = rowsAndOverlays.compactMap { $0 as? NSObject }
                .flatMap { [$0] + (($0 as? DisplayAccessibilityRow)?.links ?? []) }
            // It may be something inside a button's view, which isn't listed.
            var (outer, place) = (current as? NSObject, Int?.none)
            while place == nil, let inside = outer {
                place = elements.firstIndex { $0 === inside }
                outer = (inside as? UIView)?.superview ?? (inside as? UIAccessibilityElement)?.accessibilityContainer as? NSObject
            }
            let isLink: (NSObject) -> Bool = { $0.accessibilityTraits.contains(.link) }
            return direction == .next
                ? elements[(place.map { $0 + 1 } ?? 0)...].first(where: isLink)
                : elements[..<(place ?? elements.count)].last(where: isLink)
        }

        private func links(
            of item: DisplayController.AccessibleItem, in element: DisplayAccessibilityRow
        ) -> [DisplayAccessibilityRow] {
            guard let controller else { return [] }
            var old = element.links
            return controller.links(inItemAt: item.index).map { link in
                // VoiceOver may be on one, and must open the address it said, so each stays with its address.
                let row =
                    old.firstIndex { $0.url == link.url }.map { old.remove(at: $0) }
                    ?? DisplayAccessibilityRow(accessibilityContainer: self)
                row.url = link.url
                let rects = controller.textRects(link.range, inItem: item.id, scrollX: scrollX)
                let frame = rects.isEmpty ? item.frame : rects.reduce(.null) { $0.union($1) }
                row.accessibilityFrameInContainerSpace = frame
                row.accessibilityLabel = link.text
                row.accessibilityTraits = .link
                let point = rects.first ?? frame
                row.onActivate = { [weak self] in
                    self?.onOpenLink?(link.url, CGPoint(x: point.midX, y: point.midY))
                }
                return row
            }
        }

        private func accessibleItemElements() -> [Any] {
            guard let controller, let scrollView = superview as? UIScrollView else { return [] }
            let items = controller.accessibleItems(
                around: CGRect(
                    x: 0, y: scrollView.contentOffset.y, width: scrollView.bounds.width,
                    height: scrollView.bounds.height))
            var ordered: [(origin: CGPoint, element: Any)] = []
            var kept: [String: DisplayAccessibilityRow] = [:]
            for item in items {
                let element =
                    itemElements[item.id] ?? DisplayAccessibilityRow(accessibilityContainer: self)
                element.accessibilityFrameInContainerSpace = item.frame
                element.accessibilityIdentifier = item.id
                element.accessibilityLabel = item.label
                element.accessibilityExpandedStatus = .unsupported
                element.onActivate = nil
                switch item.role {
                case .disclosure(let isExpanded):
                    element.accessibilityTraits = .button
                    element.accessibilityExpandedStatus = isExpanded ? .expanded : .collapsed
                    element.onActivate = { [weak self] in _ = self?.onTapItem?(item.id, .zero) }
                case .staticText:
                    element.accessibilityTraits = .staticText
                case .image:
                    element.accessibilityTraits = .image
                case .heading:
                    element.accessibilityTraits = [.header, .staticText]
                }
                element.links = links(of: item, in: element)
                if element.onActivate == nil, element.links.count == 1 {
                    element.onActivate = element.links[0].onActivate
                }
                kept[item.id] = element
                ordered.append((item.frame.origin, element))
            }
            itemElements = kept
            let span = items.reduce(CGRect.null) { $0.union($1.frame) }
            for view in overlaysView?.subviews ?? [] where !view.isHidden && span.intersects(view.frame) {
                ordered.append((view.frame.origin, view))
            }
            return ordered.sorted { ($0.origin.y, $0.origin.x) < ($1.origin.y, $1.origin.x) }.map(\.element)
        }
    }
#endif
