#if os(macOS)
    public import AppKit

    @MainActor
    final class MenuActionTarget: NSObject {
        private let handler: @MainActor () -> Void

        init(_ handler: @escaping @MainActor () -> Void) {
            self.handler = handler
        }

        @objc func run(_ sender: Any?) {
            handler()
        }
    }

    extension DisplayDocumentView {
        enum Granularity {
            case character, word, paragraph
        }

        private static let lineScrollDistance: CGFloat = 40
        private static let pageScrollFraction: CGFloat = 0.9
        private static let fallbackPageHeight: CGFloat = 400
        private static let dragThreshold: CGFloat = 3
        private static let autoscrollDelay: TimeInterval = 0.1
        private static let autoscrollPeriod: TimeInterval = 0.05

        public override var acceptsFirstResponder: Bool { true }

        public override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            updateSelectionColor(isFirstResponder: true)
            return true
        }

        public override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            updateSelectionColor(isFirstResponder: false)
            return true
        }

        @objc func windowKeyStateDidChange() {
            updateSelectionColor()
        }

        func updateSelectionColor(isFirstResponder: Bool? = nil) {
            let appearance = controller.appearance
            let isActive =
                window?.isKeyWindow == true && (isFirstResponder ?? (window?.firstResponder === self))
            let color = isActive ? appearance.selectionColor : appearance.inactiveSelectionColor
            guard color != mounter.selectionColor else { return }
            mounter.selectionColor = color
            setNeedsSelectionDisplay()
        }

        public override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            let point = convert(event.locationInWindow, from: nil)
            if let hit = controller.itemID(atDocumentPoint: point),
                onTapItem?(hit.id, hit.localPoint) == true
            {
                return
            }
            guard let position = textPosition(at: point) else {
                controller.setSelection(nil)
                return
            }
            let extends = event.modifierFlags.contains(.shift)
            var granularity: Granularity =
                switch event.clickCount {
                case 2: .word
                case 3...: .paragraph
                default: .character
                }
            var anchor = DisplaySelection(caret: position)
            if granularity == .word, let word = wordRange(at: point) {
                anchor = word
            }
            if granularity == .paragraph,
                let paragraph = controller.paragraphRange(around: position, includingBreak: true)
            {
                anchor = paragraph
            }
            if extends, let ends = selectionToExtend() {
                // Clicking on by whole words or paragraphs, if that is how the selection was made.
                if event.clickCount == 1, controller.selection == lastClick?.selection { granularity = lastClick?.granularity ?? .character }
                let clicked = granularity == .word ? characterPosition(at: point) ?? position : position
                anchor = DisplaySelection(caret: isNearerStart(clicked, of: ends) ? ends.end : ends.start)
                extend(anchor, granularity: granularity, to: point)
            } else if granularity != .character {
                controller.setSelection(anchor)
            }
            trackMouse(from: event, anchor: anchor, granularity: granularity)
            lastClick = (position, controller.selection, granularity)
        }

        /// The ends of the selection, or where the last click was if it left none.
        private func selectionToExtend() -> (start: TextPosition, end: TextPosition)? {
            guard let selection = controller.selection else { return lastClick.map { ($0.position, $0.position) } }
            return controller.isBefore(selection.focus, selection.anchor) == true
                ? (selection.focus, selection.anchor) : (selection.anchor, selection.focus)
        }

        /// Whether `position` moves the start of a selection, and not its end.
        private func isNearerStart(_ position: TextPosition, of ends: (start: TextPosition, end: TextPosition)) -> Bool {
            controller.offset(from: ends.start, to: position) <= controller.offset(from: position, to: ends.end)
        }

        private func trackMouse(
            from down: NSEvent, anchor: DisplaySelection, granularity: Granularity
        ) {
            guard let window else { return }
            var last = down
            var dragged = false
            NSEvent.startPeriodicEvents(afterDelay: Self.autoscrollDelay, withPeriod: Self.autoscrollPeriod)
            // The controller owns the anchor while dragging so streaming that re-splits its text
            // keeps it on the same characters.
            controller.dragAnchor = anchor
            defer {
                NSEvent.stopPeriodicEvents()
                controller.dragAnchor = nil
            }
            var currentAnchor: DisplaySelection { controller.dragAnchor ?? anchor }
            while let event = window.nextEvent(matching: [
                .leftMouseDragged, .leftMouseUp, .periodic,
            ]) {
                switch event.type {
                case .leftMouseDragged:
                    last = event
                    let moved = hypot(
                        event.locationInWindow.x - down.locationInWindow.x,
                        event.locationInWindow.y - down.locationInWindow.y)
                    if !dragged, moved < Self.dragThreshold { continue }
                    dragged = true
                    dragTick(currentAnchor, granularity: granularity, pointer: event)
                case .periodic:
                    guard dragged else { continue }
                    dragTick(currentAnchor, granularity: granularity, pointer: last)
                default:
                    if !dragged, granularity == .character, !down.modifierFlags.contains(.shift) {
                        controller.setSelection(nil)
                        let point = convert(event.locationInWindow, from: nil)
                        if let url = controller.link(
                            atDocumentPoint: point, scrollX: regionScrollX)
                        {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    return
                }
            }
        }

        /// One step of a selection drag, with the pointer where `pointer` left it: autoscrolls toward it,
        /// then extends the selection to what lies under it whether or not that scrolled, as browsers and
        /// text views do. Text streamed in under a resting pointer, or the view following the end, changes
        /// what is there without any autoscroll.
        ///
        /// If the document doesn't scroll, the sideways-scrolling block the drag began in can. AppKit
        /// scrolls a block that is out of view to a wrong place.
        func dragTick(_ anchor: DisplaySelection, granularity: Granularity, pointer: NSEvent) {
            if !autoscroll(with: pointer), let block = scrollableRegions[anchor.anchor.itemID]?.documentView,
                !block.visibleRect.isEmpty
            {
                _ = block.autoscroll(with: pointer)
            }
            extend(anchor, granularity: granularity, to: convert(pointer.locationInWindow, from: nil))
        }

        private func extend(_ anchor: DisplaySelection, granularity: Granularity, to point: CGPoint) {
            guard let position = granularity == .word ? characterPosition(at: point) : textPosition(at: point)
            else { return }
            var focus = position
            var fixed = anchor.anchor
            let unit: DisplaySelection? =
                switch granularity {
                case .character: nil
                case .word: controller.wordRange(around: position)
                case .paragraph: controller.paragraphRange(around: position, includingBreak: true)
                }
            let anchorStart =
                controller.isBefore(anchor.anchor, anchor.focus) == false
                ? anchor.focus : anchor.anchor
            let anchorEnd = anchorStart == anchor.anchor ? anchor.focus : anchor.anchor
            if let unit {
                if controller.isBefore(position, anchorStart) == true {
                    fixed = anchorEnd
                    focus = unit.anchor
                } else {
                    fixed = anchorStart
                    focus = unit.focus
                }
            }
            let selection = DisplaySelection(anchor: fixed, focus: focus)
            controller.setSelection(
                selection.isEmpty && granularity == .character ? nil : selection)
        }

        public override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            let linkURL = controller.link(atDocumentPoint: point, scrollX: regionScrollX)
            let isOnText = controller.strictTextPosition(atDocumentPoint: point, scrollX: regionScrollX) != nil
            if isOnText, !isSelected(at: point) {
                controller.setSelection(wordRange(at: point))
            }
            let hasSelection =
                controller.hasNonEmptySelection
                && (isOnText || linkURL == nil && isPointNearSelection(point))
            guard linkURL != nil || hasSelection else { return nil }
            let menu = NSMenu()
            if let linkURL {
                menu.addItem(
                    Self.menuItem(title: "Open Link") {
                        NSWorkspace.shared.open(linkURL)
                    })
                menu.addItem(
                    Self.menuItem(title: "Copy Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(linkURL.absoluteString, forType: .string)
                    })
                if hasSelection { menu.addItem(.separator()) }
            }
            if hasSelection {
                let lookUpItem = NSMenuItem(
                    title: "Look Up", action: #selector(lookUp(_:)), keyEquivalent: "")
                lookUpItem.target = self
                menu.addItem(lookUpItem)

                let copyItem = NSMenuItem(
                    title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
                copyItem.target = self
                menu.addItem(copyItem)

                if let provider = menuActions, let context = controller.selectionContext() {
                    for custom in provider(context) {
                        let item = Self.menuItem(title: custom.title, action: custom.action)
                        if let symbol = custom.systemImage {
                            item.image = NSImage(
                                systemSymbolName: symbol, accessibilityDescription: nil)
                        }
                        menu.addItem(item)
                    }
                }
                menu.addItem(.separator())
                let shareItem = LazySelectionShareItem { [weak self] in
                    self?.controller.selectedText() ?? ""
                }
                let sharePicker = NSSharingServicePicker(items: [shareItem])
                menu.addItem(sharePicker.standardShareMenuItem)
            }
            return menu
        }

        private static func menuItem(title: String, action: @escaping @MainActor () -> Void)
            -> NSMenuItem
        {
            let handler = MenuActionTarget(action)
            let item = NSMenuItem(
                title: title, action: #selector(MenuActionTarget.run(_:)), keyEquivalent: "")
            item.target = handler
            item.representedObject = handler
            return item
        }

        public override func quickLook(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            if controller.strictTextPosition(atDocumentPoint: point, scrollX: regionScrollX) != nil,
                !isSelected(at: point), let word = wordRange(at: point)
            {
                let text = controller.text(from: word.anchor, to: word.focus)
                guard !text.isEmpty else { return }
                let anchor =
                    controller.selectionRects(from: word.anchor, to: word.focus, scrollX: regionScrollX)
                    .first.map { NSPoint(x: $0.minX, y: $0.maxY) } ?? point
                showDefinition(for: NSAttributedString(string: text), at: anchor)
                return
            }
            lookUp(nil)
        }

        public override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if !modifiers.contains(.command), !modifiers.contains(.control),
                !modifiers.contains(.option),
                event.charactersIgnoringModifiers == " "
            {
                scrollBy(deltaY: pageScrollDistance * (modifiers.contains(.shift) ? -1 : 1))
                return
            }
            didHandleKeyCommand = false
            interpretKeyEvents([event])
            if !didHandleKeyCommand {
                super.keyDown(with: event)
            }
        }

        public override func doCommand(by selector: Selector) {
            switch selector {
            case #selector(moveUp(_:)), #selector(moveDown(_:)),
                #selector(pageUp(_:)), #selector(pageDown(_:)),
                #selector(scrollPageUp(_:)), #selector(scrollPageDown(_:)),
                #selector(scrollToBeginningOfDocument(_:)), #selector(scrollToEndOfDocument(_:)),
                #selector(moveToBeginningOfDocument(_:)), #selector(moveToEndOfDocument(_:)):
                didHandleKeyCommand = true
                perform(selector, with: nil)
            case #selector(cancelOperation(_:)):
                if controller.hasNonEmptySelection {
                    didHandleKeyCommand = true
                    controller.setSelection(nil)
                }
            default:
                break
            }
        }

        public override func insertText(_ insertString: Any) {}

        public override func moveUp(_ sender: Any?) { scrollBy(deltaY: -Self.lineScrollDistance) }
        public override func moveDown(_ sender: Any?) { scrollBy(deltaY: Self.lineScrollDistance) }
        public override func pageUp(_ sender: Any?) { scrollBy(deltaY: -pageScrollDistance) }
        public override func pageDown(_ sender: Any?) { scrollBy(deltaY: pageScrollDistance) }
        public override func scrollPageUp(_ sender: Any?) { scrollBy(deltaY: -pageScrollDistance) }
        public override func scrollPageDown(_ sender: Any?) { scrollBy(deltaY: pageScrollDistance) }
        public override func scrollToBeginningOfDocument(_ sender: Any?) { setViewportTop(0) }
        public override func scrollToEndOfDocument(_ sender: Any?) {
            controller.jumpToEnd(animated: false)
        }
        public override func moveToBeginningOfDocument(_ sender: Any?) { setViewportTop(0) }
        public override func moveToEndOfDocument(_ sender: Any?) {
            controller.jumpToEnd(animated: false)
        }

        public override func cancelOperation(_ sender: Any?) {
            if controller.hasNonEmptySelection {
                controller.setSelection(nil)
            } else {
                nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender)
            }
        }

        private var pageScrollDistance: CGFloat {
            let height = viewport?.visibleHeight ?? Self.fallbackPageHeight
            return max(Self.lineScrollDistance, (height * Self.pageScrollFraction).rounded(.down))
        }

        private func scrollBy(deltaY: CGFloat) {
            guard let viewport else { return }
            setViewportTop(min(max(0, viewportTop + deltaY), controller.endTop(viewport)))
        }

        public override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard trackingAreas.isEmpty else { return }
            addTrackingArea(
                NSTrackingArea(
                    rect: .zero,
                    options: [.cursorUpdate, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                    owner: self))
        }

        public override func cursorUpdate(with event: NSEvent) {
            updateCursor(at: convert(event.locationInWindow, from: nil))
        }

        public override func mouseMoved(with event: NSEvent) {
            updateCursor(at: convert(event.locationInWindow, from: nil))
        }

        /// As a click there would: the app may take it.
        func openLink(_ url: URL, at point: CGPoint?) {
            if let point, let hit = controller.itemID(atDocumentPoint: point), onTapItem?(hit.id, hit.localPoint) == true { return }
            NSWorkspace.shared.open(url)
        }

        private func updateCursor(at point: CGPoint) {
            // The address of a link, as a text view shows it. AppKit asks for a new tool tip only once the last was removed. One the app has set stays.
            let address = controller.link(atDocumentPoint: point, scrollX: regionScrollX)?.absoluteString
            if toolTip == nil || toolTip == linkToolTip, toolTip != address {
                linkToolTip = toolTip == nil ? address : nil
                toolTip = linkToolTip
            }

            guard !controller.items.isEmpty, let index = controller.layout.index(at: point),
                let entry = controller.preparedEntry(forItemAt: index),
                let selectable = entry.content as? any SelectablePreparedItem,
                let local = controller.localPoint(
                    for: point, inItemAt: index, entry: entry, scrollX: regionScrollX, strict: true)
            else {
                NSCursor.arrow.set()
                return
            }
            if selectable.link(at: local) != nil {
                NSCursor.pointingHand.set()
            } else if controller.isSelectable(at: index), selectable.containsSelectablePoint(local) {
                NSCursor.iBeam.set()
            } else {
                NSCursor.arrow.set()
            }
        }

        /// Copies the currently selected plain text to the general pasteboard.
        @objc public func copy(_ sender: Any?) {
            let text = controller.selectedText()
            guard !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        /// Selects all selectable items in ``controller``.
        @objc public override func selectAll(_ sender: Any?) {
            controller.selectAll()
        }

        /// Opens the macOS dictionary Look Up popover for the current selection.
        @objc public func lookUp(_ sender: Any?) {
            let text = controller.selectedText()
            guard !text.isEmpty else { return }
            let rect = selectionAnchorRect
            let origin =
                rect.isNull
                ? NSPoint(x: bounds.midX, y: visibleRect.midY) : NSPoint(x: rect.minX, y: rect.maxY)
            showDefinition(for: NSAttributedString(string: text), at: origin)
        }

        public override func validRequestor(
            forSendType sendType: NSPasteboard.PasteboardType?,
            returnType: NSPasteboard.PasteboardType?
        ) -> Any? {
            if returnType == nil,
                let sendType,
                sendType == .string || sendType == Self.legacyStringPboardType,
                controller.hasNonEmptySelection
            {
                return self
            }
            return super.validRequestor(forSendType: sendType, returnType: returnType)
        }

        static let legacyStringPboardType = NSPasteboard.PasteboardType("NSStringPboardType")

        func regionScrollX(_ itemID: String) -> CGFloat {
            scrollableRegions[itemID]?.scrollX ?? 0
        }

        private func textPosition(at point: CGPoint) -> TextPosition? {
            controller.textPosition(atDocumentPoint: point, scrollX: regionScrollX)
        }

        private func characterPosition(at point: CGPoint) -> TextPosition? {
            controller.characterPosition(atDocumentPoint: point, scrollX: regionScrollX)
        }

        private func wordRange(at point: CGPoint) -> DisplaySelection? {
            characterPosition(at: point).flatMap(controller.wordRange)
        }

        /// Whether the character at `point` is selected, or a highlight is close enough to be meant.
        private func isSelected(at point: CGPoint) -> Bool {
            if let ends = controller.orderedSelection(), let position = characterPosition(at: point),
                let index = controller.itemIndex.index(for: position.itemID),
                (index, position.offset) >= ends.start, (index, position.offset) < ends.end
            {
                return true
            }
            return isPointNearSelection(point)
        }

        private func isPointNearSelection(_ point: CGPoint) -> Bool {
            controller.hasSelectionRect(near: point, scrollX: regionScrollX)
        }
    }

    @MainActor
    private final class LazySelectionShareItem: NSObject, @MainActor NSPasteboardWriting {
        private let resolve: @MainActor () -> String

        init(_ resolve: @escaping @MainActor () -> String) {
            self.resolve = resolve
        }

        func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
            [.string]
        }

        func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
            type == .string ? resolve() : nil
        }
    }

    extension DisplayDocumentView: @MainActor NSViewContentSelectionInfo {
        public var selectionAnchorRect: NSRect {
            controller.firstSelectionRect(scrollX: regionScrollX) ?? .null
        }
    }

    extension DisplayDocumentView: @MainActor NSServicesMenuRequestor {
        public func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType])
            -> Bool
        {
            guard types.contains(.string) || types.contains(Self.legacyStringPboardType) else {
                return false
            }
            let text = controller.selectedText()
            guard !text.isEmpty else { return false }
            pboard.declareTypes([.string], owner: nil)
            return pboard.setString(text, forType: .string)
        }
    }

    extension DisplayDocumentView: NSMenuItemValidation {
        public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            switch menuItem.action {
            case #selector(copy(_:)), #selector(lookUp(_:)):
                controller.hasNonEmptySelection
            case #selector(selectAll(_:)):
                !controller.items.isEmpty
            default:
                true
            }
        }
    }
#endif
