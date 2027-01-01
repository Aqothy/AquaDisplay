public import SwiftUI

/// SwiftUI view that hosts a ``DisplayController`` using native platform scrolling and selection.
///
/// Uses `DisplayDocumentView` inside an `NSScrollView` on macOS and `DisplayScrollView` on iOS. Another
/// ``controller`` gets a view of its own. Links open with the environment's `openURL`, which an app can replace.
public struct DisplayView: View {
    public let controller: DisplayController
    /// Optional provider returning custom actions appended to the selection context or edit menu.
    public var menuActions: ((DisplaySelectionContext) -> [DisplayMenuAction])?
    /// Optional provider for the menu of a link, an image, or any other item, such as a bubble or a table. With actions, a
    /// long press on iOS shows them, and doesn't select text there. On macOS, they come first in the menu of a right click.
    /// A link can always be opened and copied.
    public var itemMenu: ((DisplayMenuTarget) -> [DisplayMenuAction])?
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
        itemMenu: ((DisplayMenuTarget) -> [DisplayMenuAction])? = nil,
        overlayProvider: (any DisplayOverlayProvider)? = nil,
        imageProvider: (any DisplayImageProvider)? = nil,
        onTapItem: ((String, CGPoint) -> Bool)? = nil,
        accessibilityLabel: String = "Content"
    ) {
        self.controller = controller
        self.menuActions = menuActions
        self.itemMenu = itemMenu
        self.overlayProvider = overlayProvider
        self.imageProvider = imageProvider
        self.onTapItem = onTapItem
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        PlatformView(content: self).id(ObjectIdentifier(controller))
    }
}

#if os(macOS)
    private struct PlatformView: NSViewRepresentable {
        let content: DisplayView

        func makeNSView(context: Context) -> NSScrollView {
            let scrollView = NSScrollView()
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.documentView = DisplayDocumentView(controller: content.controller)
            updateNSView(scrollView, context: context)
            return scrollView
        }

        func updateNSView(_ scrollView: NSScrollView, context: Context) {
            let document = scrollView.documentView as? DisplayDocumentView
            document?.menuActions = content.menuActions
            document?.itemMenu = content.itemMenu
            document?.overlayProvider = content.overlayProvider
            document?.imageProvider = content.imageProvider
            document?.onTapItem = content.onTapItem
            document?.openURL = { [openURL = context.environment.openURL] in openURL($0) }
            document?.displayAccessibilityLabel = content.accessibilityLabel
        }
    }
#else
    private struct PlatformView: UIViewRepresentable {
        let content: DisplayView

        func makeUIView(context: Context) -> DisplayScrollView {
            let scrollView = DisplayScrollView(controller: content.controller)
            updateUIView(scrollView, context: context)
            return scrollView
        }

        func updateUIView(_ scrollView: DisplayScrollView, context: Context) {
            scrollView.menuActions = content.menuActions
            scrollView.itemMenu = content.itemMenu
            scrollView.overlayProvider = content.overlayProvider
            scrollView.imageProvider = content.imageProvider
            scrollView.onTapItem = content.onTapItem
            scrollView.openURL = { [openURL = context.environment.openURL] in openURL($0) }
            scrollView.accessibilityLabel = content.accessibilityLabel
            scrollView.setViewportInsets(
                UIEdgeInsets(top: content.insets.top, left: 0, bottom: content.insets.bottom, right: 0))
        }
    }
#endif
