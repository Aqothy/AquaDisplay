import Observation
import SwiftUI
import Testing

@testable import AquaDisplay

@MainActor
struct DisplayViewTests {
    @Observable @MainActor final class Chat {
        var controller = DisplayController()
        @ObservationIgnored var opened: [URL] = []
    }

    private struct Screen: View {
        let chat: Chat
        var body: some View {
            DisplayView(controller: chat.controller).environment(
                \.openURL,
                OpenURLAction { url in
                    chat.opened.append(url)
                    return .handled
                })
        }
    }

    /// As an app does that opens another chat.
    @Test func anotherControllerTakesTheOldOnesPlace() async throws {
        let chat = Chat()
        let size = CGSize(width: 300, height: 400)
        #if os(macOS)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = NSHostingView(rootView: Screen(chat: chat))
            window.contentView = view
            func layOut() { view.layoutSubtreeIfNeeded() }
        #else
            let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
            window.frame = CGRect(origin: .zero, size: size)
            window.rootViewController = UIHostingController(rootView: Screen(chat: chat))
            window.isHidden = false
            func layOut() { window.layoutIfNeeded() }
        #endif
        func shows(_ controller: DisplayController) async throws -> Bool {
            for _ in 0..<400 where controller.host?.viewport == nil {
                layOut()
                try await Task.sleep(for: .milliseconds(5))
            }
            return controller.host?.viewport?.size.width == size.width
        }
        let first = chat.controller
        #expect(try await shows(first))
        // The app opens links itself, as with SwiftUI's own text.
        let link = try #require(URL(string: "https://example.com"))
        #if os(macOS)
            (first.host as? DisplayDocumentView)?.openURL(link)
        #else
            (first.host as? DisplayScrollView)?.openURL(link)
        #endif
        #expect(chat.opened == [link])
        chat.controller = DisplayController()
        #expect(try await shows(chat.controller))
        #expect(first.host == nil)
        withExtendedLifetime(window) {}
    }
}
