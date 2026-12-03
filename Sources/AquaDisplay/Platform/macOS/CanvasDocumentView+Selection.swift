#if os(macOS)
    import AppKit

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

    @MainActor
    extension NSMenu {
        convenience init(_ menu: CanvasMenu) {
            self.init()
            for item in menu.items { addItem(Self.item(item)) }
        }

        private static func item(_ item: CanvasMenu.Item) -> NSMenuItem {
            let menuItem = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
            if let image = item.systemImage {
                menuItem.image = NSImage(systemSymbolName: image, accessibilityDescription: nil)
            }
            if let handler = item.action {
                let action = MenuActionTarget(handler)
                menuItem.target = action
                menuItem.action = #selector(MenuActionTarget.run(_:))
                menuItem.representedObject = action
            }
            if !item.children.isEmpty {
                let submenu = NSMenu()
                for child in item.children { submenu.addItem(Self.item(child)) }
                menuItem.submenu = submenu
            }
            return menuItem
        }
    }

    extension CanvasDocumentView {
        private enum Granularity {
            case character, word, paragraph
        }

        public override var acceptsFirstResponder: Bool { true }

        public override func becomeFirstResponder() -> Bool {
            defer { updateSelectionColor() }
            return super.becomeFirstResponder()
        }

        public override func resignFirstResponder() -> Bool {
            defer { updateSelectionColor() }
            return super.resignFirstResponder()
        }

        @objc func windowKeyStateDidChange() {
            updateSelectionColor()
        }

        func updateSelectionColor() {
            let appearance = controller.appearance
            let isActive = window?.isKeyWindow == true && window?.firstResponder === self
            let color = isActive ? appearance.selectionColor : appearance.inactiveSelectionColor
            guard color != mounter.selectionColor else { return }
            mounter.selectionColor = color
            setNeedsSelectionDisplay()
        }

        public override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            let point = convert(event.locationInWindow, from: nil)
            if let hit = controller.itemID(atDocumentPoint: point, columnX: columnX),
                onTapItem?(hit.id, hit.localPoint) == true
            {
                return
            }
            guard let position = textPosition(at: point) else {
                controller.setSelection(nil)
                return
            }
            let granularity: Granularity =
                switch event.clickCount {
                case 2: .word
                case 3...: .paragraph
                default: .character
                }
            var anchor = CanvasSelection(caret: position)
            if granularity == .word, let word = controller.wordRange(around: position) {
                anchor = word
            }
            if granularity == .paragraph,
                let paragraph = controller.paragraphRange(around: position)
            {
                anchor = paragraph
            }
            if event.modifierFlags.contains(.shift), let current = controller.selection {
                anchor = CanvasSelection(caret: current.anchor)
                extend(anchor, granularity: granularity, to: point)
            } else if granularity != .character {
                controller.setSelection(anchor)
            }
            trackMouse(from: event, anchor: anchor, granularity: granularity)
        }

        private func trackMouse(
            from down: NSEvent, anchor: CanvasSelection, granularity: Granularity
        ) {
            guard let window else { return }
            var last = down
            var dragged = false
            NSEvent.startPeriodicEvents(afterDelay: 0.1, withPeriod: 0.05)
            defer { NSEvent.stopPeriodicEvents() }
            while let event = window.nextEvent(matching: [
                .leftMouseDragged, .leftMouseUp, .periodic,
            ]) {
                switch event.type {
                case .leftMouseDragged:
                    last = event
                    let moved = hypot(
                        event.locationInWindow.x - down.locationInWindow.x,
                        event.locationInWindow.y - down.locationInWindow.y)
                    if !dragged, moved < 3 { continue }
                    dragged = true
                    _ = autoscroll(with: event)
                    extend(
                        anchor, granularity: granularity,
                        to: convert(event.locationInWindow, from: nil))
                case .periodic:
                    guard dragged, autoscroll(with: last) else { continue }
                    extend(
                        anchor, granularity: granularity,
                        to: convert(last.locationInWindow, from: nil))
                default:
                    if !dragged, granularity == .character, !down.modifierFlags.contains(.shift) {
                        controller.setSelection(nil)
                        let point = convert(event.locationInWindow, from: nil)
                        if let url = controller.link(
                            atDocumentPoint: point, columnX: columnX, scrollX: wideScrollX)
                        {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    return
                }
            }
        }

        private func extend(_ anchor: CanvasSelection, granularity: Granularity, to point: CGPoint)
        {
            guard let position = textPosition(at: point) else { return }
            var focus = position
            var fixed = anchor.anchor
            let unit: CanvasSelection? =
                switch granularity {
                case .character: nil
                case .word: controller.wordRange(around: position)
                case .paragraph: controller.paragraphRange(around: position)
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
            let selection = CanvasSelection(anchor: fixed, focus: focus)
            controller.setSelection(
                selection.isEmpty && granularity == .character ? nil : selection)
        }

        public override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            let linkURL = controller.link(
                atDocumentPoint: point, columnX: columnX, scrollX: wideScrollX)
            let hit = controller.strictTextPosition(
                atDocumentPoint: point, columnX: columnX, scrollX: wideScrollX)
            if let hit, !isSelected(hit), !isPointNearSelection(point) {
                controller.setSelection(controller.wordRange(around: hit))
            }
            let hasSelection =
                controller.hasValidSelection
                && (hit != nil || linkURL == nil && isPointNearSelection(point))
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
            if let hit = controller.strictTextPosition(
                atDocumentPoint: point, columnX: columnX, scrollX: wideScrollX)
            {
                if !isSelected(hit), !isPointNearSelection(point),
                    let word = controller.wordRange(around: hit)
                {
                    let text = controller.text(from: word.anchor, to: word.focus)
                    guard !text.isEmpty else { return }
                    let anchor =
                        controller.selectionRects(
                            from: word.anchor, to: word.focus, columnX: columnX,
                            scrollX: wideScrollX
                        )
                        .first.map { NSPoint(x: $0.minX, y: $0.maxY) } ?? point
                    showDefinition(for: NSAttributedString(string: text), at: anchor)
                    return
                }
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
                if controller.hasValidSelection {
                    didHandleKeyCommand = true
                    controller.setSelection(nil)
                }
            default:
                break
            }
        }

        public override func insertText(_ insertString: Any) {}

        public override func moveUp(_ sender: Any?) { scrollBy(deltaY: -40) }
        public override func moveDown(_ sender: Any?) { scrollBy(deltaY: 40) }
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
            if controller.hasValidSelection {
                controller.setSelection(nil)
            } else {
                nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender)
            }
        }

        private var pageScrollDistance: CGFloat {
            max(40, ((viewport?.visibleHeight ?? 400) * 0.9).rounded(.down))
        }

        private func scrollBy(deltaY: CGFloat) {
            setViewportTop(viewportTop + deltaY)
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

        private func updateCursor(at point: CGPoint) {
            let geometry = controller.layout
            guard !geometry.isEmpty, point.y >= 0, let index = geometry.index(at: point.y) else {
                NSCursor.arrow.set()
                return
            }
            let item = controller.items[index]
            guard let entry = controller.preparedItems[item.id],
                let selectable = entry.content as? any SelectablePreparedItem
            else {
                NSCursor.arrow.set()
                return
            }
            var local = CGPoint(x: point.x - columnX, y: point.y - geometry.offset(at: index))
            if let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion,
                local.y >= region.frame.minY
            {
                guard local.x >= region.frame.minX, local.x <= region.frame.maxX else {
                    NSCursor.arrow.set()
                    return
                }
                local.x += wideBlocks[item.id]?.scrollX ?? 0
            }
            if selectable.link(at: local) != nil {
                NSCursor.pointingHand.set()
            } else if geometry.isSelectable(at: index), selectable.containsSelectablePoint(local) {
                NSCursor.iBeam.set()
            } else {
                NSCursor.arrow.set()
            }
        }

        @objc public func copy(_ sender: Any?) {
            let text = controller.selectedText()
            guard !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        @objc public override func selectAll(_ sender: Any?) {
            controller.selectAll()
        }

        @objc public func lookUp(_ sender: Any?) {
            let text = controller.selectedText()
            guard !text.isEmpty else { return }
            let rect = selectionAnchorRect
            let origin =
                rect.isNull
                ? NSPoint(x: columnX, y: visibleRect.midY) : NSPoint(x: rect.minX, y: rect.maxY)
            showDefinition(for: NSAttributedString(string: text), at: origin)
        }

        public override func validRequestor(
            forSendType sendType: NSPasteboard.PasteboardType?,
            returnType: NSPasteboard.PasteboardType?
        ) -> Any? {
            if returnType == nil,
                let sendType,
                sendType == .string || sendType == Self.legacyStringPboardType,
                controller.hasValidSelection
            {
                return self
            }
            return super.validRequestor(forSendType: sendType, returnType: returnType)
        }

        static let legacyStringPboardType = NSPasteboard.PasteboardType("NSStringPboardType")

        public var columnX: CGFloat {
            max(0, ((bounds.width - controller.columnWidth) / 2).rounded(.down))
        }

        private func wideScrollX(_ itemID: String) -> CGFloat {
            wideBlocks[itemID]?.scrollX ?? 0
        }

        private func textPosition(at point: CGPoint) -> TextPosition? {
            controller.textPosition(atDocumentPoint: point, columnX: columnX, scrollX: wideScrollX)
        }

        private func isSelected(_ position: TextPosition) -> Bool {
            guard let ends = controller.orderedSelection(),
                let index = controller.layout.index(for: position.itemID)
            else { return false }
            let pos = (index, position.offset)
            return pos >= ends.start && pos < ends.end
        }

        private func isPointNearSelection(_ point: CGPoint) -> Bool {
            currentSelectionRects().contains { $0.insetBy(dx: -2, dy: -2).contains(point) }
        }

        private func currentSelectionRects() -> [CGRect] {
            controller.currentSelectionRects(columnX: columnX, scrollX: wideScrollX)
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

    extension CanvasDocumentView: @MainActor NSViewContentSelectionInfo {
        public var selectionAnchorRect: NSRect {
            currentSelectionRects().first ?? .null
        }
    }

    extension CanvasDocumentView: @MainActor NSServicesMenuRequestor {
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

    extension CanvasDocumentView: NSMenuItemValidation {
        public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            switch menuItem.action {
            case #selector(copy(_:)), #selector(lookUp(_:)):
                controller.hasValidSelection
            case #selector(selectAll(_:)):
                !controller.items.isEmpty
            default:
                true
            }
        }
    }
#endif
