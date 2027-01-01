import AquaText
import CoreGraphics
import Foundation
import Testing
@testable import AquaDisplay

#if os(macOS)
    import AppKit
#endif

@MainActor
struct ImageItemTests {
    @Test func sizingModesComputeExactGeometryAndAllocateZeroBands() throws {
        let ctx = DisplayContext(appearance: .testAppearance)

        let aspect = ImageItem(
            id: "a",
            source: .key("k1"),
            sizing: .aspectRatio(1.5),
            insets: DisplayEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10),
            cornerRadius: 12)
        let aspectPrepared = try #require(
            aspect.prepare(for: DisplaySizeConstraint(width: 320), context: ctx, previous: nil)
                as? ImageItem.Prepared)
        #expect(aspectPrepared.size == CGSize(width: 320, height: 216))
        #expect(aspectPrepared.slot.frame == CGRect(x: 10, y: 8, width: 300, height: 200))
        #expect(aspectPrepared.paintedBounds(in: aspectPrepared.size) == .zero)
        #expect(aspect.estimatedSize(for: DisplaySizeConstraint(width: 320), context: ctx) == aspectPrepared.size)

        let fit = ImageItem(
            id: "b",
            source: .key("k2"),
            sizing: .aspectFit(naturalSize: CGSize(width: 1200, height: 900), maxHeight: 200),
            contentMode: .aspectFit)
        let fitPrepared = try #require(
            fit.prepare(for: DisplaySizeConstraint(width: 400), context: ctx, previous: nil)
                as? ImageItem.Prepared)
        #expect(fitPrepared.size.height == 200)
        #expect(fitPrepared.slot.frame.width == 267)
        #expect(fitPrepared.slot.frame.height == 200)

        let fixed = ImageItem(
            id: "c",
            source: .key("k3"),
            sizing: .aspectFit(naturalSize: CGSize(width: 80, height: 80)))
        let fixedPrepared = try #require(
            fixed.prepare(for: DisplaySizeConstraint(width: 300), context: ctx, previous: nil)
                as? ImageItem.Prepared)
        #expect(fixedPrepared.size == CGSize(width: 300, height: 80))
        #expect(fixedPrepared.slot.frame == CGRect(x: 0, y: 0, width: 80, height: 80))
    }

    /// However many images without a description are between them.
    @Test func voiceOverFindsTheNextRowPastImagesWithoutALabel() {
        let images = (0..<300).map { ImageItem(id: "image \($0)", source: .key("k"), sizing: .aspectFit(naturalSize: CGSize(width: 80, height: 80))) }
        let controller = DisplayController()
        controller.attach(FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 800))))
        controller.setItems([TextItem(id: "first", text: "First")] + images + [TextItem(id: "last", text: "Last")])
        #expect(controller.accessibleItems(around: CGRect(x: 0, y: 0, width: 400, height: 800)).map(\.label) == ["First", "Last"])
    }

    @Test func feedCombinesImageItemsAndTextItemsWithZeroCLS() async throws {
        let img1 = try TestImageHelpers.makeSolidImage(width: 400, height: 600, r: 0.2, g: 0.5, b: 0.9)
        let img2 = try TestImageHelpers.makeSolidImage(width: 600, height: 400, r: 0.2, g: 0.5, b: 0.9)
        let items: [any DisplayItem] = [
            ImageItem(id: "p1", source: .image(img1), sizing: .aspectRatio(CGFloat(img1.width) / CGFloat(img1.height)), cornerRadius: 12, accessibilityLabel: "Tall photo"),
            ImageItem(id: "p2", source: .image(img2), sizing: .aspectRatio(CGFloat(img2.width) / CGFloat(img2.height)), cornerRadius: 12, accessibilityLabel: "Wide photo"),
            TextItem(id: "t1", text: "Caption card"),
        ]

        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 420, height: 800)))
        controller.attach(host)
        controller.setItems(items)
        let beforeFrames = (0..<3).map { controller.layout.frame(forItemAt: $0) }
        try await TestImageHelpers.waitUntil { host.isContentVisible }
        let afterFrames = (0..<3).map { controller.layout.frame(forItemAt: $0) }

        #expect(beforeFrames[0] == afterFrames[0])
        #expect(beforeFrames[1] == afterFrames[1])
        #expect(afterFrames[0].height > afterFrames[1].height)

        let accessible = controller.accessibleItems(around: CGRect(x: 0, y: 0, width: 420, height: 800))
        let imageElements = accessible.filter { $0.role == .image }
        #expect(imageElements.map(\.label) == ["Tall photo", "Wide photo"])
    }

    #if os(macOS)
        @Test func macDocumentHostMountsImageProviderAndExposesImageAccessibilityRole() throws {
            let img = try TestImageHelpers.makeSolidImage(width: 120, height: 90, r: 0.2, g: 0.5, b: 0.9)
            let controller = DisplayController()
            controller.setItems([
                ImageItem(id: "photo", source: .image(img), sizing: .aspectRatio(CGFloat(img.width) / CGFloat(img.height)), cornerRadius: 8, accessibilityLabel: "Sunset")
            ])

            let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
            controller.waitsForLayouts()
            let documentView = DisplayDocumentView(controller: controller)
            scrollView.documentView = documentView
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 300, height: 400),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = scrollView
            documentView.layoutSubtreeIfNeeded()
            controller.ensureVisibleItemsReady(in: CGRect(x: 0, y: 0, width: 300, height: 400))
            documentView.layoutSubtreeIfNeeded()

            let children = (documentView.accessibilityChildren() ?? [])
                .compactMap { $0 as? NSAccessibilityElement }
            let imageElement = try #require(children.first { $0.accessibilityRole() == .image })
            #expect(imageElement.accessibilityLabel() == "Sunset")
        }
    #endif
}
