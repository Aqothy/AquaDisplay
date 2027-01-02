#if os(macOS)
    public import AppKit

    /// Finds text, at the top right of the scroll view.
    final class DisplayFindBarView: NSView, NSTextFieldDelegate {
        private static let size = NSSize(width: 320, height: 36)
        /// From the edges of the view.
        private static let margin: CGFloat = 12
        /// Around and between the buttons, whose corners share their center with those of the bar.
        private static let padding: CGFloat = 4

        private weak var documentView: DisplayDocumentView?
        let searchField = NSTextField()
        let countLabel = NSTextField(labelWithString: "")
        private(set) lazy var caseButton = button("textformat", "Match Case", #selector(searchAgain))
        private lazy var previousButton = button("chevron.up", "Previous Match", shortcut: " (⇧⌘G)", #selector(goToPrevious))
        private lazy var nextButton = button("chevron.down", "Next Match", shortcut: " (⌘G)", #selector(goToNext))

        init(documentView: DisplayDocumentView) {
            self.documentView = documentView
            super.init(frame: .zero)
            isHidden = true
            autoresizingMask = [.minXMargin, .maxYMargin]
            setAccessibilityRole(.group)
            setAccessibilityLabel("Find")
            addContent()
            documentView.controller.onFindResultsDidChange = { [weak self] in self?.showCount() }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func cancelOperation(_ sender: Any?) { dismiss() }

        /// Searches for the selection, or else for what was searched for last, here or in another app.
        func present() {
            guard let documentView else { return }
            let wasHidden = isHidden
            if wasHidden {
                isHidden = false
                place()
            }
            // While the field has the focus, the selection is an old one.
            if window?.firstResponder === documentView, let (text, match) = documentView.controller.selectedMatch {
                search(for: text, from: match)
            } else if wasHidden {
                search(for: NSPasteboard(name: .find).string(forType: .string) ?? searchField.stringValue)
            }
            searchField.selectText(nil)
        }

        /// A scroll view ignores constraints of what is in it.
        private func place() {
            guard let scrollView = superview as? NSScrollView else { return }
            let clip = scrollView.contentView.frame
            let width = min(Self.size.width, clip.width - 2 * Self.margin)
            let top = max(scrollView.safeAreaInsets.top, scrollView.contentView.contentInsets.top)
            frame = NSRect(x: clip.maxX - width - Self.margin, y: top + Self.margin, width: width, height: Self.size.height)
        }

        @objc func dismiss() {
            guard !isHidden else { return }
            if (window?.firstResponder as? NSView)?.isDescendant(of: self) == true { window?.makeFirstResponder(documentView) }
            isHidden = true
            documentView?.controller.clearFind()
        }

        func search(for query: String, from start: DisplayFindMatch? = nil) {
            let pasteboard = NSPasteboard(name: .find)
            if !query.isEmpty, query != pasteboard.string(forType: .string) {
                pasteboard.clearContents()
                pasteboard.setString(query, forType: .string)
            }
            if searchField.stringValue != query { searchField.stringValue = query }
            documentView?.controller.search(for: query, isCaseSensitive: caseButton.state == .on, from: start)
        }

        @objc private func searchAgain() { search(for: searchField.stringValue) }

        @objc private func goToPrevious() { step(forward: false) }
        @objc private func goToNext() { step(forward: true) }

        func step(forward: Bool) {
            guard !isHidden else { return present() }
            guard let controller = documentView?.controller, !controller.findMatches.isEmpty else { return }
            controller.stepFindMatch(forward: forward)
            NSAccessibility.post(
                element: self, notification: .announcementRequested,
                userInfo: [
                    .announcement: "Match \(controller.find.activeIndex + 1) of \(controller.findMatches.count)",
                    .priority: NSAccessibilityPriorityLevel.low.rawValue,
                ])
        }

        private func showCount() {
            guard let find = documentView?.controller.find else { return }
            let count = find.matches.count
            let (active, total) = (min(find.activeIndex + 1, count).formatted(), count.formatted())
            countLabel.stringValue = find.query.isEmpty ? "" : "\(active)/\(total)"
            countLabel.cell?.setAccessibilityValue(find.query.isEmpty ? "" : count == 0 ? "No results" : "\(active) of \(total)")
            for button in [previousButton, nextButton] { button.isEnabled = count > 0 }
        }

        func controlTextDidChange(_ notification: Notification) { searchAgain() }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(insertNewline(_:)): step(forward: NSApp.currentEvent?.modifierFlags.contains(.shift) != true)
            case #selector(cancelOperation(_:)): dismiss()
            default: return false
            }
            return true
        }

        private func addContent() {
            searchField.isBordered = false
            searchField.drawsBackground = false
            searchField.focusRingType = .none
            searchField.font = .systemFont(ofSize: NSFont.systemFontSize)
            searchField.placeholderString = "Find"
            searchField.usesSingleLineMode = true
            searchField.cell?.isScrollable = true
            searchField.setAccessibilitySubrole(.searchField)
            searchField.delegate = self
            searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
            searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            countLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            countLabel.textColor = .secondaryLabelColor
            caseButton.setButtonType(.pushOnPushOff)

            let text = NSStackView(views: [searchField, countLabel])
            text.alignment = .firstBaseline
            let divider = NSBox()
            divider.boxType = .separator
            divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
            divider.heightAnchor.constraint(equalToConstant: 16).isActive = true
            let content = NSStackView(views: [
                text, divider, caseButton, previousButton, nextButton, button("xmark", "Close", shortcut: " (Esc)", #selector(dismiss)),
            ])
            content.spacing = Self.padding
            content.setCustomSpacing(10, after: text)
            content.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: Self.padding)
            let surface = surface(with: content)
            surface.frame = bounds
            surface.autoresizingMask = [.width, .height]
            addSubview(surface)
        }

        private func surface(with content: NSView) -> NSView {
            if #available(macOS 26, *) {
                let glass = NSGlassEffectView()
                glass.cornerRadius = Self.size.height / 2
                glass.contentView = content
                return glass
            }
            let material = NSVisualEffectView()
            material.material = .popover
            material.blendingMode = .withinWindow
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = 10
            material.layer?.cornerCurve = .continuous
            material.addSubview(content)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: material.leadingAnchor), content.trailingAnchor.constraint(equalTo: material.trailingAnchor),
                content.topAnchor.constraint(equalTo: material.topAnchor), content.bottomAnchor.constraint(equalTo: material.bottomAnchor),
            ])
            shadow = NSShadow()
            shadow?.shadowColor = .black.withAlphaComponent(0.3)
            shadow?.shadowBlurRadius = 8
            return material
        }

        private func button(_ symbol: String, _ label: String, shortcut: String = "", _ action: Selector) -> NSButton {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
            let button = NSButton(image: image, target: self, action: action)
            button.bezelStyle = .accessoryBar
            button.showsBorderOnlyWhileMouseInside = true
            if #available(macOS 26, *) { button.borderShape = .circle }
            button.toolTip = label + shortcut
            button.setAccessibilityLabel(label)
            button.widthAnchor.constraint(equalToConstant: Self.size.height - 2 * Self.padding).isActive = true
            button.heightAnchor.constraint(equalTo: button.widthAnchor).isActive = true
            return button
        }
    }

    extension DisplayController {
        /// Shows the find bar, as `Cmd+F` does.
        public func presentFind() { (host as? DisplayDocumentView)?.performFindAction(.showFindInterface) }

        public func dismissFind() { (host as? DisplayDocumentView)?.performFindAction(.hideFindInterface) }
    }

    extension DisplayDocumentView {
        var isFindBarVisible: Bool { findBar?.isHidden == false }

        /// The items of the Find menu.
        @objc public override func performTextFinderAction(_ sender: Any?) {
            let tag = (sender as? any NSValidatedUserInterfaceItem)?.tag ?? (sender as? NSControl)?.tag
            tag.flatMap(NSTextFinder.Action.init).map(performFindAction)
        }

        /// The same in older menus, which have the same tags.
        @objc public func performFindPanelAction(_ sender: Any?) { performTextFinderAction(sender) }

        func performFindAction(_ action: NSTextFinder.Action) {
            if findBar == nil {
                let bar = DisplayFindBarView(documentView: self)
                enclosingScrollView?.addSubview(bar)
                findBar = bar
            }
            switch action {
            case .showFindInterface, .setSearchString: findBar?.present()
            case .hideFindInterface: findBar?.dismiss()
            case .nextMatch: findBar?.step(forward: true)
            case .previousMatch: findBar?.step(forward: false)
            default: break
            }
        }

        func canPerformFindAction(_ action: NSTextFinder.Action?) -> Bool {
            switch action {
            case .showFindInterface: true
            case .hideFindInterface: isFindBarVisible
            case .setSearchString: controller.hasNonEmptySelection
            case .nextMatch, .previousMatch: !isFindBarVisible || !controller.findMatches.isEmpty
            default: false
            }
        }

        /// Also while another view has the focus, such as the field of a chat to write in, unless that finds text itself.
        public override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let (focus, flags) = (window?.firstResponder, event.modifierFlags.intersection([.command, .shift, .option, .control]))
            let isFocused = focus === self
            let isTaken = !isFocused && focus is DisplayDocumentView || (focus as? NSTextView).map { $0.usesFindBar || $0.usesFindPanel } == true
            let action: NSTextFinder.Action? =
                switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
                case ("f", .command): .showFindInterface
                case ("g", .command) where isFocused || isFindBarVisible: .nextMatch
                case ("g", [.command, .shift]) where isFocused || isFindBarVisible: .previousMatch
                case ("e", .command) where isFocused && controller.hasNonEmptySelection: .setSearchString
                default: nil
                }
            guard let action, !isTaken, !isHiddenOrHasHiddenAncestor else { return super.performKeyEquivalent(with: event) }
            performFindAction(action)
            return true
        }
    }
#endif
