import SwiftUI

public struct AquaCanvasView {
    public let controller: CanvasController
    public var menuActions: ((CanvasSelectionContext) -> [CanvasMenuAction])?
    public var accessoryMenu: ((String) -> CanvasMenu?)?
    public var onResolveCopy: ((String) -> String)?
    public var onTapItem: ((String, CGPoint) -> Bool)?
    public var accessibilityLabel: String

    #if os(iOS)
        public var insets = EdgeInsets()

        public func viewportInsets(_ insets: EdgeInsets) -> AquaCanvasView {
            var view = self
            view.insets = insets
            return view
        }
    #endif

    public init(
        controller: CanvasController,
        menuActions: ((CanvasSelectionContext) -> [CanvasMenuAction])? = nil,
        accessoryMenu: ((String) -> CanvasMenu?)? = nil,
        onResolveCopy: ((String) -> String)? = nil,
        onTapItem: ((String, CGPoint) -> Bool)? = nil,
        accessibilityLabel: String = "Canvas"
    ) {
        self.controller = controller
        self.menuActions = menuActions
        self.accessoryMenu = accessoryMenu
        self.onResolveCopy = onResolveCopy
        self.onTapItem = onTapItem
        self.accessibilityLabel = accessibilityLabel
    }
}

#if os(macOS)
    extension AquaCanvasView: NSViewRepresentable {
        public func makeNSView(context: Context) -> NSScrollView {
            let scrollView = NSScrollView()
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.documentView = CanvasDocumentView(controller: controller)
            updateNSView(scrollView, context: context)
            return scrollView
        }

        public func updateNSView(_ scrollView: NSScrollView, context: Context) {
            if (scrollView.documentView as? CanvasDocumentView)?.controller !== controller {
                scrollView.documentView = CanvasDocumentView(controller: controller)
            }
            let document = scrollView.documentView as? CanvasDocumentView
            document?.menuActions = menuActions
            document?.accessoryMenu = accessoryMenu
            document?.onResolveCopy = onResolveCopy
            document?.onTapItem = onTapItem
            document?.canvasAccessibilityLabel = accessibilityLabel
        }
    }
#else
    extension AquaCanvasView: UIViewRepresentable {
        public func makeUIView(context: Context) -> CanvasScrollView {
            let scrollView = CanvasScrollView(controller: controller)
            updateUIView(scrollView, context: context)
            return scrollView
        }

        public func updateUIView(_ scrollView: CanvasScrollView, context: Context) {
            scrollView.menuActions = menuActions
            scrollView.accessoryMenu = accessoryMenu
            scrollView.onResolveCopy = onResolveCopy
            scrollView.onTapItem = onTapItem
            scrollView.setViewportInsets(
                UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0))
        }
    }
#endif
