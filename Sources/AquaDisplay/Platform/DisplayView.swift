import SwiftUI

public struct DisplayView {
    public let controller: DisplayController
    public var menuActions: ((DisplaySelectionContext) -> [DisplayMenuAction])?
    public var overlayProvider: (any DisplayOverlayProvider)?
    public var onTapItem: ((String, CGPoint) -> Bool)?
    public var accessibilityLabel: String

    #if os(iOS)
        public var insets = EdgeInsets()

        public func viewportInsets(_ insets: EdgeInsets) -> DisplayView {
            var view = self
            view.insets = insets
            return view
        }
    #endif

    public init(
        controller: DisplayController,
        menuActions: ((DisplaySelectionContext) -> [DisplayMenuAction])? = nil,
        overlayProvider: (any DisplayOverlayProvider)? = nil,
        onTapItem: ((String, CGPoint) -> Bool)? = nil,
        accessibilityLabel: String = "Content"
    ) {
        self.controller = controller
        self.menuActions = menuActions
        self.overlayProvider = overlayProvider
        self.onTapItem = onTapItem
        self.accessibilityLabel = accessibilityLabel
    }
}

#if os(macOS)
    extension DisplayView: NSViewRepresentable {
        public func makeNSView(context: Context) -> NSScrollView {
            let scrollView = NSScrollView()
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.documentView = DisplayDocumentView(controller: controller)
            updateNSView(scrollView, context: context)
            return scrollView
        }

        public func updateNSView(_ scrollView: NSScrollView, context: Context) {
            if (scrollView.documentView as? DisplayDocumentView)?.controller !== controller {
                scrollView.documentView = DisplayDocumentView(controller: controller)
            }
            let document = scrollView.documentView as? DisplayDocumentView
            document?.menuActions = menuActions
            document?.overlayProvider = overlayProvider
            document?.onTapItem = onTapItem
            document?.displayAccessibilityLabel = accessibilityLabel
        }
    }
#else
    extension DisplayView: UIViewRepresentable {
        public func makeUIView(context: Context) -> DisplayScrollView {
            let scrollView = DisplayScrollView(controller: controller)
            updateUIView(scrollView, context: context)
            return scrollView
        }

        public func updateUIView(_ scrollView: DisplayScrollView, context: Context) {
            scrollView.menuActions = menuActions
            scrollView.overlayProvider = overlayProvider
            scrollView.onTapItem = onTapItem
            scrollView.setViewportInsets(
                UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0))
        }
    }
#endif
