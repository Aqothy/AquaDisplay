#if os(macOS)
    import AppKit

    final class CanvasAccessoryButton: NSButton {
        private static var symbolCache: [String: NSImage] = [:]

        private static func symbolImage(_ name: String) -> NSImage? {
            if let cached = symbolCache[name] { return cached }
            guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
                return nil
            }
            symbolCache[name] = img
            return img
        }

        private(set) var accessory: CanvasAccessory.Kind?
        var onResolveCopy: ((String) -> String)?
        var onMenu: ((String, NSButton) -> Void)?
        private var resetTask: Task<Void, Never>?
        private var shown: (symbol: String, label: String)?

        func matchesKind(of kind: CanvasAccessory.Kind) -> Bool {
            shown?.symbol == Self.defaultSymbol(for: kind)
        }

        private static func defaultSymbol(for kind: CanvasAccessory.Kind) -> String {
            switch kind {
            case .copy, .lazyCopy: "square.on.square"
            case .menu(_, let symbol, _): symbol
            }
        }

        init() {
            super.init(frame: .zero)
            isBordered = false
            imagePosition = .imageOnly
            imageScaling = .scaleNone
            contentTintColor = .secondaryLabelColor
            symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            target = self
            action = #selector(press)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func show(_ accessory: CanvasAccessory.Kind) {
            guard accessory != self.accessory else { return }
            self.accessory = accessory
            if resetTask == nil { showCopied(false) }
        }

        func resetForReuse() {
            accessory = nil
            resetTask?.cancel()
            resetTask = nil
            onResolveCopy = nil
            onMenu = nil
        }

        @objc private func press() {
            guard let accessory else { return }
            switch accessory {
            case .copy(let text, _):
                copyToPasteboard(text)
            case .lazyCopy(let id, _):
                if let text = onResolveCopy?(id), !text.isEmpty {
                    copyToPasteboard(text)
                }
            case .menu(let id, _, _):
                onMenu?(id, self)
            }
        }

        private func copyToPasteboard(_ text: String) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            showCopied(true)
            resetTask?.cancel()
            resetTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                self?.resetTask = nil
                self?.showCopied(false)
            }
        }

        private func showCopied(_ copied: Bool) {
            let (symbol, label): (String, String) =
                switch accessory {
                case .copy(_, let label), .lazyCopy(_, let label):
                    copied ? ("checkmark", "Copied") : ("square.on.square", label)
                case .menu(_, let symbol, let label):
                    (symbol, label)
                case nil:
                    ("square.on.square", "")
                }
            guard shown?.symbol != symbol || shown?.label != label else { return }
            if shown?.symbol != symbol { image = Self.symbolImage(symbol) }
            shown = (symbol, label)
            toolTip = label
            setAccessibilityLabel(label)
        }
    }
#endif
