import CoreGraphics
import Foundation
import IOSurface
import QuartzCore
import Testing

@testable import AquaDisplay
@testable import AquaText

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
        layer.show(itemID: "row", entry: entry, appearance: appearance, scale: 2)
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

    /// A layer that showed an item, was put away, and shows it again looks as it did.
    @Test func aReusedLayerShowsTheSameItemAgain() throws {
        let content = Painted(backgroundShape: DisplayBackgroundShape(frame: CGRect(x: 0, y: 0, width: 9, height: 9), fill: .secondary))
        let key = LayoutKey(contentVersion: 0, width: content.size.width, themeVersion: 0)
        let entry = PreparedEntry(itemID: "row", key: key, content: content)
        let appearance = DisplayAppearance.testAppearance
        let layer = mountedLayer(entry, appearance: appearance)
        let shape = try #require(layer.sublayers?.first { !($0 is DisplayBandLayer) })
        #expect(!shape.isHidden)
        layer.resetForReuse()
        #expect(shape.isHidden)
        layer.show(itemID: "row", entry: entry, appearance: appearance, scale: 2)
        #expect(!shape.isHidden)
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
        layer.show(itemID: "row", entry: entry(1, width: 1_100), appearance: appearance, scale: 2)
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
            itemID: "row",
            entry: PreparedEntry(
                itemID: "row", key: LayoutKey(contentVersion: 1, width: content.size.width, themeVersion: 0),
                content: Painted(painted: small)), appearance: .testAppearance, scale: 2)
        #expect((layer.sublayers ?? []).compactMap { ($0 as? DisplayBandLayer)?.frame } == [small])
        layer.show(
            itemID: "row", entry: PreparedEntry(itemID: "row", key: key, content: content), appearance: .testAppearance,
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
            layer.show(itemID: "row", entry: wider, appearance: context.appearance, scale: 2)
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
            itemID: "row", entry: before, appearance: appearance, scale: 2, colorSpace: displayP3)
        let bands = layer.sublayers?.compactMap { $0 as? DisplayBandLayer } ?? []
        #expect(!bands.isEmpty)
        #expect(bands.allSatisfy { !$0.isCurrent })
    }

    private final class MountRecorder: DisplayItemMounterDelegate {
        var regionOrigins: [String: CGPoint] = [:]
        var overlayOrigins: [String: CGPoint] = [:]
        var showOverlayCalls = 0
        var moveOverlayCalls = 0
        func showScrollableRegion(
            itemID: String, region: DisplayScrollableRegion, key: LayoutKey, origin: CGPoint,
            drawn: CGRect, visible: CGRect
        ) { regionOrigins[itemID] = origin }
        func removeScrollableRegion(itemID: String) { regionOrigins[itemID] = nil }
        func showOverlays(itemID: String, slots: [DisplayOverlaySlot], origin: CGPoint) {
            showOverlayCalls += 1
            overlayOrigins[itemID] = origin
        }
        func moveOverlays(itemID: String, origin: CGPoint, bottom: CGFloat) {
            moveOverlayCalls += 1
            overlayOrigins[itemID] = origin
        }
        func removeOverlays(itemID: String) { overlayOrigins[itemID] = nil }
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

        let mounter = DisplayItemMounter(container: CALayer())
        let recorder = MountRecorder()
        mounter.delegate = recorder
        let width = controller.itemWidth
        func place(at top: CGFloat) {
            mounter.place(
                controller, visible: CGRect(x: 0, y: top, width: width, height: 400),
                documentWidth: width, appearance: .testAppearance, scale: 2, showsContent: true)
        }
        place(at: 0)
        #expect(recorder.regionOrigins["m#0"]?.y == 400)
        #expect(recorder.showOverlayCalls == 1)
        #expect(recorder.moveOverlayCalls == 0)
        place(at: 1_050)
        #expect(recorder.regionOrigins["m#0"]?.y == 400)
        controller.setSizes(["spacer": CGSize(width: 400, height: 450)])
        mounter.invalidate()
        place(at: 1_100)
        #expect(recorder.regionOrigins["m#0"]?.y == 450)
        #expect(recorder.overlayOrigins["m#0"]?.y == 450)
        #expect(recorder.showOverlayCalls == 1)
        #expect(recorder.moveOverlayCalls == 1)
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
        let recorder = MountRecorder()
        mounter.delegate = recorder
        let visible = CGRect(x: 0, y: 0, width: 300, height: 200)
        mounter.place(
            controller, visible: visible, documentWidth: 300, appearance: .testAppearance,
            scale: 2, showsContent: true)
        #expect(recorder.showOverlayCalls == 1)

        controller.storePreparedItem(
            PreparedEntry(itemID: "r0", key: key, content: RevisionOverlayPrepared(visualRevision: 2)))
        mounter.invalidate()
        mounter.place(
            controller, visible: visible, documentWidth: 300, appearance: .testAppearance,
            scale: 2, showsContent: true)
        #expect(recorder.showOverlayCalls == 2)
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
        let region = DisplayScrollableRegion(
            content: prepared, frame: CGRect(x: 0, y: 0, width: 300, height: 60), contentWidth: 500)
        tiles.show(
            itemID: "s0", region: region, key: key, appearance: .testAppearance, scale: 2,
            colorSpace: DisplayRasterizer.defaultColorSpace,
            drawn: CGRect(x: 0, y: 0, width: 300, height: 60),
            visible: CGRect(x: 0, y: 0, width: 300, height: 60),
            columns: 5_000...5_300, frameDraws: nil)
        tiles.reset()

        // Stale preparedRect far from visible is discarded rather than mounting the whole document.
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                laysOutItems: false,
                scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 300, height: 200)))
        controller.attach(host)
        let items: [any DisplayItem] = (0..<500).map { TestTextItem(id: "i\($0)", text: "Row \($0)") }
        controller.setItems(items)
        for i in items.indices {
            controller.storePreparedItem(
                PreparedEntry(
                    itemID: items[i].id, key: controller.currentKey(forItemAt: i),
                    content: EmptyPreparedItem(width: 300, height: 40)))
        }
        let container = CALayer()
        let mounter = DisplayItemMounter(container: container)
        mounter.prepare(CGRect(x: 0, y: 0, width: 300, height: 600))
        mounter.place(
            controller, visible: CGRect(x: 0, y: 19_000, width: 300, height: 200),
            documentWidth: 300, appearance: .testAppearance, scale: 2, showsContent: true)
        #expect((container.sublayers?.count ?? 0) < 30)
    }

    @Test func oversizedItemClipsSelectionLayerToWindowAndFollowsScroll() throws {
        let context = DisplayContext(appearance: .testAppearance)
        let tallText = (0..<1_000).map { "Line \($0) with text for selection" }.joined(separator: "\n")
        let item = TextItem(id: "tall", text: tallText)
        let prepared = item.prepare(for: DisplaySizeConstraint(width: 300), context: context, previous: nil)
        #expect(prepared.size.height > DisplayItemLayer.maxSelectionLayerDimension)
        let key = LayoutKey(contentVersion: 0, width: 300, themeVersion: context.themeVersion)
        let entry = PreparedEntry(itemID: "tall", key: key, content: prepared)

        let layer = DisplayItemLayer()
        layer.frame = CGRect(x: 0, y: 0, width: 300, height: prepared.size.height)
        layer.show(itemID: "tall", entry: entry, appearance: .testAppearance, scale: 2)
        layer.showSelection(0..<tallText.utf16.count, color: CGColor(gray: 0.5, alpha: 0.3))
        let topVisible = CGRect(x: 0, y: 0, width: 300, height: 600)
        layer.drawBands(in: CGRect(x: 0, y: 0, width: 300, height: 1200), visible: topVisible)
        let selLayer = try #require(layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        #expect(selLayer.frame.height <= DisplayItemLayer.maxSelectionLayerDimension)
        #expect(selLayer.frame.contains(topVisible))

        let deepVisible = CGRect(x: 0, y: 10_000, width: 300, height: 600)
        layer.drawBands(in: CGRect(x: 0, y: 9_400, width: 300, height: 1_800), visible: deepVisible)
        #expect(selLayer.frame.height <= DisplayItemLayer.maxSelectionLayerDimension)
        #expect(selLayer.frame.contains(deepVisible))
        #expect(selLayer.path?.isEmpty == false)
    }
}
