#if os(macOS)
    import AppKit
    import CoreGraphics
    import Foundation
    import Testing
    @testable import AquaDisplay

    @MainActor
    struct MacDocumentHostTests {
        private func makeHostedView(
            controller: CanvasController, size: NSSize = NSSize(width: 720, height: 480)
        ) -> (window: NSWindow, scrollView: NSScrollView, document: CanvasDocumentView) {
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
            scrollView.hasVerticalScroller = true
            let document = CanvasDocumentView(controller: controller)
            scrollView.documentView = document
            window.contentView = scrollView
            window.layoutIfNeeded()
            return (window, scrollView, document)
        }

        @Test func initialAlignmentLandsOnEndAndShows() {
            let config = CanvasConfiguration(
                laysOutItems: false,
                scrollBehavior: .centeredColumn(maxWidth: 680, anchorEdge: .bottom, pinsToEnd: true)
            )
            let controller = CanvasController(configuration: config)
            let items = (0..<30).map { TestTextItem(id: "m\($0)", text: "Message \($0)") }
            controller.setItems(
                items, measuredHeights: Dictionary(uniqueKeysWithValues: items.map { ($0.id, 60) }))
            let (window, _, document) = makeHostedView(controller: controller)
            withExtendedLifetime(window) {
                #expect(document.alphaValue == 1)
                #expect(abs(document.viewportTop - (1_800 - 480)) < 1)
            }
        }

        @Test func wideBlockKeepsSidewaysOffsetAcrossRemounts() async throws {
            let config = CanvasConfiguration(
                laysOutItems: true,
                scrollBehavior: .centeredColumn(maxWidth: 400, anchorEdge: .top, pinsToEnd: false))
            let controller = CanvasController(configuration: config)
            let longLine = String(
                repeating: "let value = compute(alpha, beta, gamma) + ", count: 20)
            let items: [any CanvasItem] =
                [WideCodeTestItem(id: "code", code: longLine)]
                + (0..<60).map { TestTextItem(id: "t\($0)", text: "Filler line \($0)") }
            controller.setItems(items)
            let (window, scrollView, document) = makeHostedView(
                controller: controller, size: NSSize(width: 500, height: 400))
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            try withExtendedLifetime(window) {
                #expect(!controller.isAwaitingInitialAlignment)
                document.needsLayout = true
                document.layoutSubtreeIfNeeded()
                let scroller = try #require(document.wideBlocks["code"])
                scroller.contentView.scroll(to: NSPoint(x: 180, y: 0))
                scroller.reflectScrolledClipView(scroller.contentView)
                #expect(abs((controller.scrollableRegionOffsets["code"] ?? 0) - 180) < 2)

                let bottom = max(0, document.frame.height - scrollView.contentSize.height)
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: bottom))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                document.layoutSubtreeIfNeeded()
                #expect(document.wideBlocks["code"] == nil)

                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
                document.layoutSubtreeIfNeeded()
                #expect(abs((document.wideBlocks["code"]?.scrollX ?? 0) - 180) < 2)
            }
        }

        @Test func selectAllAndCopyProducesExactPlainText() async throws {
            let config = CanvasConfiguration(
                laysOutItems: true,
                scrollBehavior: .centeredColumn(maxWidth: 500, anchorEdge: .top, pinsToEnd: false))
            let controller = CanvasController(configuration: config)
            let items: [any CanvasItem] = [
                TestTextItem(id: "a", text: "Hello AquaCanvas"),
                TestTextItem(id: "b", text: "Second line"),
            ]
            controller.setItems(items)
            let (window, _, document) = makeHostedView(controller: controller)
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            withExtendedLifetime(window) {
                #expect(!controller.isAwaitingInitialAlignment)
                document.selectAll(nil)
                #expect(controller.selectedText() == "Hello AquaCanvas\nSecond line")
                #expect(document.selectionAnchorRect != .null)
            }
        }
    }
#endif
