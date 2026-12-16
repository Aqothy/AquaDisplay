public import SwiftUI

/// SwiftUI view that hosts a ``DisplayController`` using native platform scrolling and selection.
///
/// Uses `DisplayDocumentView` inside an `NSScrollView` on macOS and `DisplayScrollView` on iOS.
/// On iOS, attach `.id(...)` if you replace ``controller`` with a different instance at runtime so
/// SwiftUI recreates the underlying scroll view.
public struct DisplayView {
    public let controller: DisplayController
    /// Optional provider returning custom actions appended to the selection context or edit menu.
    public var menuActions: ((DisplaySelectionContext) -> [DisplayMenuAction])?
    public var overlayProvider: (any DisplayOverlayProvider)?
    /// Optional asynchronous image loader for ``ImagePreparedItem`` slots.
    public var imageProvider: (any DisplayImageProvider)?
    /// Optional tap handler receiving `(itemID, itemLocalPoint)`.
    ///
    /// Return `true` to consume the tap and skip default link opening or selection clearing.
    public var onTapItem: ((String, CGPoint) -> Bool)?
    /// Accessibility label exposed on the scroll document container.
    public var accessibilityLabel: String

    #if os(iOS)
        public var insets = EdgeInsets()

        /// Returns a copy of this view with updated top and bottom viewport insets on iOS.
        ///
        /// When insets change during a system keyboard animation, `DisplayScrollView` animates
        /// the inset transition in lockstep with the keyboard curve.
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
        imageProvider: (any DisplayImageProvider)? = nil,
        onTapItem: ((String, CGPoint) -> Bool)? = nil,
        accessibilityLabel: String = "Content"
    ) {
        self.controller = controller
        self.menuActions = menuActions
        self.overlayProvider = overlayProvider
        self.imageProvider = imageProvider
        self.onTapItem = onTapItem
        self.accessibilityLabel = accessibilityLabel
    }
}

#if os(macOS)
    extension DisplayView: NSViewRepresentable {
        public func makeNSView(context: Context) -> NSScrollView {
            let scrollView = DisplayDocumentScrollView()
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
            document?.imageProvider = imageProvider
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
            scrollView.imageProvider = imageProvider
            scrollView.onTapItem = onTapItem
            scrollView.accessibilityLabel = accessibilityLabel
            scrollView.setViewportInsets(
                UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0))
        }
    }
#endif
