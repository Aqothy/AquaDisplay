import AppKit
import AquaDisplay

/// A list in a window of its own.
@MainActor final class Window {
    let controller: DisplayController
    let document: DisplayDocumentView
    let scrollView = NSScrollView()
    let window: NSWindow

    init(_ controller: DisplayController = DisplayController(), size: CGSize) {
        self.controller = controller
        document = DisplayDocumentView(controller: controller)
        scrollView.hasVerticalScroller = true
        scrollView.documentView = document
        window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: 200, y: 200), size: size), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.title = "AquaDisplay check"
        window.contentView = scrollView
    }
}

func pause(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }
