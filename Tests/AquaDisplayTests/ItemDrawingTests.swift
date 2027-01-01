import CoreGraphics
import Foundation
import IOSurface
import QuartzCore
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// What the layers of items show, and when they are drawn again.
@Suite(.serialized)
@MainActor
struct ItemDrawingTests {
    @Test func aSurfaceForAppsHasTheSizeTheyAskedFor() throws {
        let item = EmptyPreparedItem(width: 100, height: 20)
        let surface = try #require(
            DisplayRasterizer.rasterize(item, rect: CGRect(x: 0, y: 0, width: 100, height: 20), scale: 2))
        #expect(surface.width == 200 && surface.height == 40)
    }

    /// All of `size` in red.
    private struct Red: DisplayPreparedItem {
        let size: CGSize
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(clip)
        }
    }

    private func pixels(_ surface: IOSurface, row: Int, count: Int) -> [UInt32] {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let start = (surface.baseAddress + row * surface.bytesPerRow).assumingMemoryBound(to: UInt32.self)
        return Array(UnsafeBufferPointer(start: start, count: count))
    }

    /// A row that is drawn into a bitmap of another one looks as in a new one, also in the row of pixels below, which
    /// shows at a fraction of a pixel.
    @Test func aSpareBitmapShowsNothingOfWhatItHad() throws {
        let spare = SpareBitmaps()
        func raster(_ content: any DisplayPreparedItem, _ space: CFString = CGColorSpace.sRGB) throws -> BandRaster {
            BandRaster(
                content: content, appearance: .testAppearance, rect: CGRect(origin: .zero, size: content.size), scale: 2,
                colorSpace: try #require(CGColorSpace(name: space)))
        }
        let red = try #require(raster(Red(size: CGSize(width: 190, height: 120))).draw(reusing: spare))
        #expect(red.surface.width == 384 && red.surface.height == 256)
        spare.add(red)
        let text = TextItem(id: "", text: "Text").prepare(
            for: DisplaySizeConstraint(width: 180), context: DisplayContext(appearance: .testAppearance), previous: nil)
        let content = TextItem(id: "", text: String(repeating: "Some text. ", count: 14)).prepare(
            for: DisplaySizeConstraint(width: 180), context: DisplayContext(appearance: .testAppearance), previous: nil)
        #expect(text.size.height < 64 && (64..<128).contains(content.size.height))
        let new = try #require(raster(content).draw(reusing: nil))
        // One of another size or color space isn't for it.
        #expect(try #require(raster(text).draw(reusing: spare)).surface !== red.surface)
        #expect(try #require(raster(content, CGColorSpace.displayP3).draw(reusing: spare)).surface !== red.surface)
        let reused = try #require(raster(content).draw(reusing: spare))
        #expect(reused.surface === red.surface)
        for row in 0..<new.surface.height {
            #expect(pixels(reused.surface, row: row, count: 360) == pixels(new.surface, row: row, count: 360))
        }
        #expect(pixels(reused.surface, row: new.surface.height, count: 360).allSatisfy { $0 == 0 })
    }

    /// A scroll that goes on frees the sizes that no band needs any more.
    @Test func spareBitmapsThatNobodyTakesAreFreed() throws {
        let (spare, space, start) = (SpareBitmaps(), DisplayRasterizer.defaultColorSpace, ContinuousClock.now)
        spare.add(try #require(BandBitmap(width: 128, height: 128, space)), at: start)
        spare.add(try #require(BandBitmap(width: 256, height: 128, space)), at: start + .seconds(1))
        #expect(spare.take(width: 128, height: 128, space) == nil)
    }

    /// What is still on the screen isn't drawn over, and a list that rests keeps no memory for it.
    @Test func bitmapsInUseAndOldOnesAreNotTaken() throws {
        let spare = SpareBitmaps(), space = DisplayRasterizer.defaultColorSpace
        func bitmap() throws -> BandBitmap { try #require(BandBitmap(width: 2_048, height: 1_024, space)) }
        func take() -> IOSurface? { spare.take(width: 2_048, height: 1_024, space)?.surface }
        let shown = try bitmap()
        shown.surface.incrementUseCount()
        spare.add(shown)
        #expect(take() == nil)
        shown.surface.decrementUseCount()
        #expect(take() === shown.surface)
        // Of 8 MB each, the eight newest fit.
        let bitmaps = try (0..<10).map { _ in try bitmap() }
        for bitmap in bitmaps { spare.add(bitmap) }
        #expect((0..<9).map { _ in take() } == bitmaps.reversed().prefix(8).map(\.surface) + [nil])
        spare.add(shown)
        spare.removeAll()
        #expect(take() == nil)
    }

    @Test func discardedBackgroundBandBitmapReturnsToSpareBitmaps() async throws {
        let (spare, space) = (SpareBitmaps(), DisplayRasterizer.defaultColorSpace)
        let queue = RasterQueue(spare: spare)
        let band = DisplayBandLayer()
        let rect = CGRect(x: 0, y: 0, width: 160, height: 90)
        let raster = BandRaster(
            content: Red(size: rect.size), appearance: .testAppearance, rect: rect, scale: 2, colorSpace: space)
        queue.submit(band, raster, distance: 0)
        band.invalidate()
        try await TestImageHelpers.waitUntil { !queue.isDrawing }
        #expect(spare.take(width: 384, height: 256, space) != nil)
    }

    private func preparedParagraph(_ text: String, version: Int) -> PreparedEntry {
        let context = DisplayContext(appearance: .testAppearance)
        let item = TestTextItem(id: "row", text: text)
        let key = LayoutKey(contentVersion: version, width: 400, themeVersion: context.themeVersion)
        return PreparedEntry(
            itemID: "row", key: key,
            content: item.prepare(
                for: DisplaySizeConstraint(width: 400), context: context, previous: nil))
    }

    private func mountedLayer(_ entry: PreparedEntry, appearance: DisplayAppearance)
        -> DisplayItemLayer
    {
        let layer = DisplayItemLayer()
        layer.frame = CGRect(x: 0, y: 0, width: entry.key.width, height: entry.height)
        layer.show(entry, appearance: appearance, scale: 2)
        layer.drawBands(in: layer.bounds, visible: layer.bounds)
        return layer
    }

    private struct Painted: DisplayPreparedItem {
        let size = CGSize(width: 2_000, height: 1_500)
        /// Two bands and a part of a third, in both directions.
        var painted = CGRect(x: 30, y: 20, width: 2 * DisplayItemLayer.bandWidth + 160, height: 2 * DisplayItemLayer.bandHeight + 100)
        var backgroundShape: DisplayBackgroundShape?
        func paintedBounds(in itemSize: CGSize) -> CGRect { painted }
        func unchangedHeight(from previous: any DisplayPreparedItem) -> CGFloat { .infinity }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
    }

    /// When wide text grows sideways, only the columns that end elsewhere are drawn again.
    @Test func bandsThatWidenAreDrawnAgain() {
        func entry(_ version: Int, width: CGFloat) -> PreparedEntry {
            let content = Painted(painted: CGRect(x: 0, y: 0, width: width, height: 100))
            let key = LayoutKey(contentVersion: version, width: content.size.width, themeVersion: 0)
            return PreparedEntry(itemID: "row", key: key, content: content)
        }
        let appearance = DisplayAppearance.testAppearance
        let layer = mountedLayer(entry(0, width: 1_000), appearance: appearance)
        layer.show(entry(1, width: 1_100), appearance: appearance, scale: 2)
        let bands = (layer.sublayers ?? []).compactMap { $0 as? DisplayBandLayer }.sorted { $0.frame.minX < $1.frame.minX }
        #expect(bands.map(\.isCurrent) == [true, false])
    }

    /// The bands of a large item meet without gaps or overlaps, and end where its painting does.
    @Test func bandsTileWhatIsPainted() {
        let content = Painted()
        let key = LayoutKey(contentVersion: 0, width: content.size.width, themeVersion: 0)
        let layer = mountedLayer(
            PreparedEntry(itemID: "row", key: key, content: content), appearance: .testAppearance)
        let frames = (layer.sublayers ?? []).compactMap { ($0 as? DisplayBandLayer)?.frame }
        #expect(frames.count == 9)
        #expect(frames.reduce(.null) { $0.union($1) } == content.painted)
        #expect(frames.reduce(0) { $0 + $1.width * $1.height } == content.painted.width * content.painted.height)
        // None stay behind when it shrinks by whole bands.
        let small = CGRect(x: 0, y: 0, width: DisplayItemLayer.bandWidth, height: DisplayItemLayer.bandHeight)
        layer.show(
            PreparedEntry(
                itemID: "row", key: LayoutKey(contentVersion: 1, width: content.size.width, themeVersion: 0),
                content: Painted(painted: small)), appearance: .testAppearance, scale: 2)
        #expect((layer.sublayers ?? []).compactMap { ($0 as? DisplayBandLayer)?.frame } == [small])
        layer.show(
            PreparedEntry(itemID: "row", key: key, content: content), appearance: .testAppearance,
            scale: 2)
        // Only what is asked for is drawn.
        layer.releaseBands(outside: .null)
        // Where four meet.
        let corner = CGPoint(x: content.painted.minX + small.width, y: content.painted.minY + small.height)
        layer.drawBands(in: CGRect(x: 0, y: corner.y + 10, width: corner.x - 10, height: 10), visible: .null)
        #expect((layer.sublayers ?? []).count { $0 is DisplayBandLayer } == 1)
        layer.releaseBands(outside: .null)
        layer.drawBands(in: CGRect(origin: corner, size: .zero).insetBy(dx: -5, dy: -5), visible: .null)
        #expect((layer.sublayers ?? []).count { $0 is DisplayBandLayer } == 4)
        layer.releaseBands(outside: CGRect(x: 100, y: 100, width: 10, height: 10))
        #expect((layer.sublayers ?? []).count { $0 is DisplayBandLayer } == 1)
    }

    @Test func aBandIsCurrentOnlyWithWhatItShowsNow() {
        let band = DisplayBandLayer()
        #expect(!band.isCurrent)
        band.show(nil)
        #expect(band.isCurrent)
        band.invalidate()
        #expect(!band.isCurrent && !band.isPending)
        band.show(nil)
        band.release()
        #expect(!band.isCurrent)
    }

    /// The list follows a reply down as it grows, and draws only the part that is new.
    @Test func aReplyThatGrowsIsNotDrawnAgain() async throws {
        struct Reply: DisplayItem {
            struct Content: DisplayPreparedItem {
                let size: CGSize, drawings: Gate
                func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) { drawings.pass() }
                func unchangedHeight(from previous: any DisplayPreparedItem) -> CGFloat { previous.size.height }
            }
            let id = "reply", height: CGFloat, drawings: Gate
            func isContentEqual(to other: any DisplayItem) -> Bool { (other as? Reply)?.height == height }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 1_000)
            }
            func prepare(for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?) -> any DisplayPreparedItem {
                Content(size: CGSize(width: constraint.width, height: height), drawings: drawings)
            }
        }
        let drawings = Gate(isOpen: true)
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .bottomPinned))
        controller.setItems([Reply(height: 3_000, drawings: drawings)])
        let rig = HostRig(controller: controller, size: CGSize(width: 400, height: 500))
        #expect(await rig.settle() == nil)
        let before = drawings.runs
        for step in 1...20 {
            controller.replaceItems(0..<1, with: [Reply(height: 3_000 + CGFloat(step) * 20, drawings: drawings)])
            rig.layOut()
        }
        #expect(await rig.settle() == nil)
        // The last band each time, and two where the reply reaches into the next one.
        #expect((20...22).contains(drawings.runs - before))
        #expect(rig.visibleRect.maxY == 3_400)
    }

    /// The nearest bands are drawn first, and none whose text changed meanwhile.
    @Test func bandsOutOfViewAreDrawnInTheBackground() async throws {
        let raster = BandRaster(
            content: EmptyPreparedItem(), appearance: .testAppearance, rect: CGRect(x: 0, y: 0, width: 30, height: 30), scale: 2,
            colorSpace: DisplayRasterizer.defaultColorSpace)
        let bands = (0..<20).map { _ in DisplayBandLayer() }
        for (index, band) in bands.enumerated() { RasterQueue.shared.submit(band, raster, distance: CGFloat(index)) }
        #expect(bands.allSatisfy { $0.isPending && !$0.isCurrent })
        bands[19].invalidate()
        try await TestImageHelpers.waitUntil { bands.dropLast().allSatisfy(\.isCurrent) }
        #expect(bands.dropLast().allSatisfy { $0.contents != nil && !$0.isPending })
        #expect(!bands[19].isCurrent && bands[19].contents == nil)
    }

    /// A band that is late is asked for again in each frame of a scroll.
    @Test func aBandThatIsAskedForAgainIsDrawnOnce() async throws {
        struct Drawing: DisplayPreparedItem {
            let gate: Gate, size = CGSize(width: 30, height: 30)
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) { gate.pass() }
        }
        func raster(_ gate: Gate) -> BandRaster {
            BandRaster(
                content: Drawing(gate: gate), appearance: .testAppearance, rect: CGRect(x: 0, y: 0, width: 30, height: 30), scale: 2,
                colorSpace: DisplayRasterizer.defaultColorSpace)
        }
        let (first, gate, queue) = (Gate(), Gate(isOpen: true), RasterQueue())
        let (other, band) = (DisplayBandLayer(), DisplayBandLayer())
        queue.submit(other, raster(first), distance: 0)
        for _ in 0..<4 { queue.submit(band, raster(gate), distance: 0) }
        first.open()
        try await TestImageHelpers.waitUntil { band.isCurrent && !queue.isDrawing }
        #expect(gate.runs == 1)
    }

    /// Most rows of a chat are short, and look the same at every width of a window that is resized.
    @Test func aNewWidthRedrawsOnlyTextThatWrapsAnew() {
        let context = DisplayContext(appearance: .testAppearance)
        func entry(_ item: TextItem, width: CGFloat) -> PreparedEntry {
            PreparedEntry(
                itemID: "row", key: LayoutKey(contentVersion: 0, width: width, themeVersion: context.themeVersion),
                content: item.prepare(for: DisplaySizeConstraint(width: width), context: context, previous: nil))
        }
        for (text, isKept) in [("Two short\nlines", true), (String(repeating: "many words ", count: 30), false)] {
            let item = TextItem(id: "row", text: text)
            let layer = mountedLayer(entry(item, width: 400), appearance: context.appearance)
            let wider = entry(item, width: 520)
            layer.frame.size = CGSize(width: 520, height: wider.height)
            layer.show(wider, appearance: context.appearance, scale: 2)
            let bands = layer.sublayers?.compactMap { $0 as? DisplayBandLayer } ?? []
            #expect(!bands.isEmpty)
            #expect(bands.allSatisfy { $0.isCurrent == isKept })
        }
    }

    @Test func colorSpaceChangeInvalidatesMountedBands() throws {
        let appearance = DisplayAppearance.testAppearance
        let before = preparedParagraph("Colors", version: 0)
        let layer = mountedLayer(before, appearance: appearance)
        let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        layer.show(
            before, appearance: appearance, scale: 2, colorSpace: displayP3)
        let bands = layer.sublayers?.compactMap { $0 as? DisplayBandLayer } ?? []
        #expect(!bands.isEmpty)
        #expect(bands.allSatisfy { !$0.isCurrent })
    }

    /// Gives views for overlays, and notes how often each is set up.
    private final class OverlayRecorder: DisplayOverlayProvider {
        var configured: [String] = []
        func makeOverlayView(reuseIdentifier: String) -> DisplayPlatformView { DisplayPlatformView(frame: .zero) }
        func configureOverlayView(_ view: DisplayPlatformView, for slot: DisplayOverlaySlot) {
            configured.append(slot.payload as? String ?? "")
        }
    }

    private struct RegionAndOverlayItem: DisplayItem, Equatable {
        let id: String
        let code: String
        func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
            CGSize(width: constraint.width, height: 60)
        }
        func prepare(
            for constraint: DisplaySizeConstraint, context: DisplayContext,
            previous: DisplayPreviousPrepared?
        ) -> any DisplayPreparedItem {
            let wide = WideCodeTestItem(id: id, code: code).prepare(
                for: constraint, context: context, previous: nil)
            let prepared = wide as? WideCodeTestItem.Prepared
            return Prepared(wide: prepared, width: constraint.width)
        }
        struct Prepared: ScrollableRegionPreparedItem, OverlayPreparedItem {
            let wide: WideCodeTestItem.Prepared?
            let width: CGFloat
            var size: CGSize { wide?.size ?? CGSize(width: width, height: 60) }
            var scrollableRegion: DisplayScrollableRegion? { wide?.scrollableRegion }
            func overlaySlots() -> [DisplayOverlaySlot] {
                [
                    DisplayOverlaySlot(
                        id: "btn", reuseIdentifier: "btn",
                        frame: CGRect(x: 0, y: 0, width: 24, height: 24), payload: "copy")
                ]
            }
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
                wide?.draw(in: context, clip: clip, displayContext: displayContext)
            }
        }
    }

    /// The app's jumps show the rows there, and prepare those past the screen, as when the reader scrolls there.
    @Test(arguments: [false, true], [nil, "r200"])
    func aJumpPreparesAroundIt(whileCollapsed: Bool, target: String?) async throws {
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 400)))
        let controller = DisplayController()
        controller.setItems((0..<400).map { TestTextItem(id: "r\($0)", text: "Row \($0)") })
        controller.attach(host)
        try await TestImageHelpers.waitUntil { !controller.isAwaitingInitialAlignment && controller.preparedEntry(forItemAt: 20) != nil }
        if whileCollapsed {
            host.viewport = nil
            controller.viewportDidChange()
        }
        host.placementRequests = 0
        if let target { controller.scrollToItem(target) } else { controller.jumpToEnd() }
        if whileCollapsed {
            host.viewport = DisplayViewport(size: CGSize(width: 400, height: 400))
            controller.viewportDidChange()
        }
        #expect(host.placementRequests > 0)
        let around = CGRect(x: 0, y: host.viewportTop - 400, width: 400, height: 1_200)
        try await TestImageHelpers.waitUntil {
            controller.layout.indices(overlapping: around).allSatisfy { controller.preparedEntry(forItemAt: $0) != nil }
        }
        #expect(host.viewportTop > 3_000)
    }

    @Test func keptItemScrollableRegionAndOverlaysFollowOriginChanges() {
        let config = DisplayConfiguration(
            laysOutItems: false,
            scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false))
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 400)))
        controller.attach(host)
        let long = Array(repeating: String(repeating: "wide ", count: 60), count: 4)
            .joined(separator: "\n")
        controller.setItems(
            [
                TestTextItem(id: "spacer", text: "spacer"),
                RegionAndOverlayItem(id: "m#0", code: long),
                TestTextItem(id: "tail", text: "tail"),
            ],
            measuredSizes: [
                "spacer": CGSize(width: 400, height: 400),
                "m#0": CGSize(width: 400, height: 60),
                "tail": CGSize(width: 400, height: 3_000),
            ])
        let ctx = controller.context
        let constraint = DisplaySizeConstraint(width: 400)
        let spacerEntry = PreparedEntry(
            itemID: "spacer", key: controller.currentKey(forItemAt: 0),
            content: controller.items[0].prepare(for: constraint, context: ctx, previous: nil))
        let codeEntry = PreparedEntry(
            itemID: "m#0", key: controller.currentKey(forItemAt: 1),
            content: controller.items[1].prepare(for: constraint, context: ctx, previous: nil))
        controller.storePreparedItem(spacerEntry)
        controller.storePreparedItem(codeEntry)
        controller.setSizes([
            "spacer": CGSize(width: 400, height: 400),
            "m#0": codeEntry.size,
            "tail": CGSize(width: 400, height: 3_000),
        ])

        let overlays = DisplayPlatformView(frame: .zero)
        let mounter = DisplayItemMounter(container: CALayer(), overlays: overlays)
        let recorder = OverlayRecorder()
        #expect(mounter.setOverlayProvider(recorder))
        var regionTop: CGFloat? { mounter.mounted["m#0"]?.region?.frame.minY }
        let width = controller.itemWidth
        func place(at top: CGFloat) {
            mounter.place(
                controller, visible: CGRect(x: 0, y: top, width: width, height: 400),
                documentWidth: width, appearance: .testAppearance, scale: 2, showsContent: true)
        }
        place(at: 0)
        #expect(regionTop == 400 && overlays.subviews.map(\.frame.minY) == [400])
        place(at: 1_050)
        #expect(regionTop == 400)
        controller.setSizes(["spacer": CGSize(width: 400, height: 450)])
        mounter.invalidate()
        place(at: 1_100)
        #expect(regionTop == 450 && overlays.subviews.map(\.frame.minY) == [450])
        #expect(recorder.configured == ["copy"])
    }

    /// What is just out of view is drawn in the background, and a small scroll can get there first.
    @Test func aSmallScrollShowsNothingThatIsStillBeingDrawn() {
        let controller = DisplayController()
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 800)))
        controller.setItems((0..<8).map { TextItem(id: "\($0)", text: String(repeating: "Some words to wrap. ", count: 300)) })
        controller.attach(host)
        let container = CALayer()
        let mounter = DisplayItemMounter(container: container)
        let appearance = DisplayAppearance.testAppearance
        var (rng, top) = (TestRNG(seed: 1), CGFloat(2_000))
        for step in 0..<200 {
            let visible = CGRect(x: 0, y: top, width: 400, height: 800)
            controller.ensureVisibleItemsReady(in: visible)
            if mounter.needsPlacement(visible: visible) {
                mounter.place(
                    controller, visible: visible, documentWidth: 400, appearance: appearance, scale: 1, showsContent: true)
            }
            // This test never waits, so nothing drawn in the background is shown.
            let empty = (container.sublayers ?? []).flatMap { $0.sublayers ?? [] }.filter {
                $0.contents == nil && $0.convert($0.bounds, to: container).intersects(visible)
            }
            #expect(empty.isEmpty, "\(step)")
            top = min(max(0, top + CGFloat(rng.int(in: -90..<91))), controller.layout.totalHeight - 800)
        }
    }

    /// The view of wide code may have shown another item before, of another size and scrolled to another place.
    @Test func wideCodeIsDrawnOnceWhereverTheReaderLeftIt() async throws {
        final class Drawn: Sendable { let parts = Mutex<[String]>([]) }
        struct Wide: DisplayItem, ScrollableRegionPreparedItem {
            struct Code: DisplayPreparedItem {
                let id: String, size: CGSize, drawn: Drawn
                func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
                    drawn.parts.withLock { $0.append("\(id) \(clip)") }
                }
            }
            let id: String, code: Code
            var size: CGSize { CGSize(width: 400, height: code.size.height) }
            var scrollableRegion: DisplayScrollableRegion? {
                DisplayScrollableRegion(
                    content: code, frame: CGRect(origin: .zero, size: size), contentWidth: code.size.width)
            }
            func isContentEqual(to other: any DisplayItem) -> Bool { id == other.id }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize { size }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem { self }
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
        }
        let (drawn, controller) = (Drawn(), DisplayController())
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 400, height: 400)))
        controller.setItems(
            (0..<60).map { index in
                let size = CGSize(width: 1_200 + CGFloat(index % 7) * 100, height: 80 + CGFloat(index % 5) * 30)
                return Wide(id: "\(index)", code: Wide.Code(id: "\(index)", size: size, drawn: drawn))
            })
        for index in 0..<60 { controller.scrollableRegionOffsets["\(index)"] = CGFloat(index % 4) * 150 }
        controller.attach(host)
        let mounter = DisplayItemMounter(container: CALayer())
        for step in 0..<12 {
            let visible = CGRect(x: 0, y: CGFloat(step * 5 % 12) * 500, width: 400, height: 400)
            controller.ensureVisibleItemsReady(in: visible)
            drawn.parts.withLock { $0 = [] }
            mounter.place(
                controller, visible: visible, documentWidth: 400, appearance: .testAppearance, scale: 2, showsContent: true)
            // Those out of view are drawn later.
            let parts = drawn.parts.withLock { $0 }
            #expect(!parts.isEmpty && Set(parts).count == parts.count)
            let inView = Set(controller.layout.indices(overlapping: visible).map(String.init))
            #expect(parts.allSatisfy { part in inView.contains { part.hasPrefix($0 + " ") } }, "\(step)")
            for (id, view) in mounter.mounted.compactMapValues(\.region) { #expect(view.scrollX == controller.scrollableRegionOffsets[id]) }
        }
    }

    @Test func visualRevisionUpdateRefreshesOverlaysUnderSameLayoutKey() {
        struct RevisionOverlayPrepared: OverlayPreparedItem {
            let visualRevision: Int
            var size: CGSize { CGSize(width: 300, height: 50) }
            func overlaySlots() -> [DisplayOverlaySlot] {
                [
                    DisplayOverlaySlot(
                        id: "badge", reuseIdentifier: "badge",
                        frame: CGRect(x: 0, y: 0, width: 24, height: 24),
                        payload: "rev-\(visualRevision)")
                ]
            }
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
        }

        let controller = DisplayController(
            configuration: DisplayConfiguration(
                laysOutItems: false,
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 200)))
        controller.attach(host)
        controller.setItems([TestTextItem(id: "r0", text: "item")])
        let key = controller.currentKey(forItemAt: 0)
        controller.storePreparedItem(
            PreparedEntry(itemID: "r0", key: key, content: RevisionOverlayPrepared(visualRevision: 1)))
        let mounter = DisplayItemMounter(container: CALayer())
        let recorder = OverlayRecorder()
        #expect(mounter.setOverlayProvider(recorder))
        let visible = CGRect(x: 0, y: 0, width: 300, height: 200)
        mounter.place(
            controller, visible: visible, documentWidth: 300, appearance: .testAppearance,
            scale: 2, showsContent: true)
        #expect(recorder.configured == ["rev-1"])

        controller.storePreparedItem(
            PreparedEntry(itemID: "r0", key: key, content: RevisionOverlayPrepared(visualRevision: 2)))
        mounter.invalidate()
        mounter.place(
            controller, visible: visible, documentWidth: 300, appearance: .testAppearance,
            scale: 2, showsContent: true)
        #expect(recorder.configured == ["rev-1", "rev-2"])
    }

    @Test func badRectsScalesAndColumnsDrawNothing() {
        let prepared = EmptyPreparedItem(width: 200, height: 60)
        #expect(DisplayRasterizer.rasterize(prepared, rect: .null, scale: 2) == nil)
        #expect(DisplayRasterizer.rasterize(prepared, rect: .infinite, scale: 2) == nil)
        #expect(
            DisplayRasterizer.rasterize(
                prepared, rect: CGRect(x: 0, y: 0, width: 100, height: 40), scale: .nan) == nil)
        #expect(
            DisplayRasterizer.rasterize(
                prepared, rect: CGRect(x: 0, y: 0, width: 100, height: 40), scale: -2) == nil)

        // Displays have color spaces without a name.
        let unnamed = CGColorSpace(
            calibratedRGBWhitePoint: [0.9505, 1.0, 1.0890], blackPoint: nil, gamma: [2.2, 2.2, 2.2], matrix: nil)
        let inUnnamed = unnamed.flatMap {
            DisplayRasterizer.rasterize(prepared, rect: CGRect(x: 0, y: 0, width: 100, height: 40), colorSpace: $0)
        }
        #expect(inUnnamed != nil)

        // ScrollableRegionTiles survives columns scrolled far past a shrunk contentWidth.
        let tiles = ScrollableRegionTiles()
        let key = LayoutKey(contentVersion: 0, width: 300, themeVersion: 0)
        let frame = CGRect(x: 0, y: 0, width: 300, height: 60)
        tiles.show(
            DisplayScrollableRegion(content: prepared, frame: frame, contentWidth: 500),
            of: PreparedEntry(itemID: "s0", key: key, content: prepared), at: frame, columns: 5_000...5_300,
            Placement(
                controller: DisplayController(), visible: frame, drawn: frame, isDownward: true, appearance: .testAppearance,
                scale: 2, colorSpace: DisplayRasterizer.defaultColorSpace, showsContent: true))
    }

    @Test func oversizedItemClipsSelectionLayerToWindowAndFollowsScroll() throws {
        let context = DisplayContext(appearance: .testAppearance)
        let tallText = (0..<1_000).map { "Line \($0) with text for selection" }.joined(separator: "\n")
        let item = TextItem(id: "tall", text: tallText)
        let prepared = item.prepare(for: DisplaySizeConstraint(width: 300), context: context, previous: nil)
        let key = LayoutKey(contentVersion: 0, width: 300, themeVersion: context.themeVersion)
        let entry = PreparedEntry(itemID: "tall", key: key, content: prepared)

        let layer = DisplayItemLayer()
        layer.frame = CGRect(x: 0, y: 0, width: 300, height: prepared.size.height)
        layer.show(entry, appearance: .testAppearance, scale: 2)
        layer.showSelection(0..<tallText.utf16.count, color: CGColor(gray: 0.5, alpha: 0.3))
        let topVisible = CGRect(x: 0, y: 0, width: 300, height: 600)
        layer.drawBands(in: CGRect(x: 0, y: 0, width: 300, height: 1200), visible: topVisible)
        let selLayer = try #require(layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        #expect(selLayer.frame == CGRect(x: 0, y: 0, width: 300, height: 1200))

        let deepVisible = CGRect(x: 0, y: 10_000, width: 300, height: 600)
        layer.drawBands(in: CGRect(x: 0, y: 9_400, width: 300, height: 1_800), visible: deepVisible)
        #expect(selLayer.frame == CGRect(x: 0, y: 9_400, width: 300, height: 1_800))
        #expect(selLayer.path?.isEmpty == false)

        // Nothing sticks out of an item that got narrower.
        layer.frame.size.width = 200
        layer.drawBands(in: deepVisible, visible: CGRect(x: 0, y: 10_000, width: 200, height: 600))
        #expect(selLayer.frame.width == 200)
    }
}
