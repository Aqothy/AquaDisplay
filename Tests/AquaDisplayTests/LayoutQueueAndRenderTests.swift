import CoreGraphics
import Foundation
import IOSurface
import ObjectiveC
import QuartzCore
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

#if os(macOS)
    import AppKit
#endif

@MainActor
struct LayoutQueueAndRenderTests {

    @Test func layoutQueueDeduplicatesIdenticalJobAndRunsNewWidth() async throws {
        let context = DisplayContext()
        let delivered = Mutex<[LayoutKey]>([])
        let queue = LayoutQueue(concurrency: 2) { result, _, _, _ in
            if case .prepared(let entry) = result {
                delivered.withLock { $0.append(entry.key) }
            }
        }
        let gate = Gate()
        let item = GatedItem(id: "r1", gate: gate)
        let key1 = LayoutKey(contentVersion: 0, width: 400, themeVersion: context.themeVersion)
        let key2 = LayoutKey(contentVersion: 0, width: 320, themeVersion: context.themeVersion)
        let job1 = LayoutQueue.Job(
            id: "prepare|r1", work: .prepare(.init(item: item, key: key1, context: context)),
            priority: 0)
        let job2 = LayoutQueue.Job(
            id: "prepare|r1", work: .prepare(.init(item: item, key: key2, context: context)),
            priority: 0)

        queue.enqueueUrgent([job1], generation: 1)
        for _ in 0..<100 where gate.runs == 0 {
            try await Task.sleep(for: .milliseconds(2))
        }
        queue.enqueueUrgent([job1], generation: 1)
        queue.enqueueUrgent([job2], generation: 2)
        await queue.drainMailbox()
        gate.open()

        for _ in 0..<80 where delivered.withLock({ $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let keys = delivered.withLock { $0 }
        #expect(keys == [key1, key2])
        #expect(gate.runs == 2)
    }

    @Test func pausedBackfillWaitsUntilResumedWhileUrgentRuns() async throws {
        let context = DisplayContext()
        let urgentDelivered = Mutex<Int>(0)
        let backfillDelivered = Mutex<Int>(0)
        let queue = LayoutQueue(concurrency: 2) { _, isBackfill, _, _ in
            if isBackfill {
                backfillDelivered.withLock { $0 += 1 }
            } else {
                urgentDelivered.withLock { $0 += 1 }
            }
        }
        queue.setBackfillPaused(true)
        let backItem = TestTextItem(id: "b1", text: "Backfill content")
        let urgItem = TestTextItem(id: "u1", text: "Urgent content")
        let key = LayoutKey(contentVersion: 0, width: 400, themeVersion: context.themeVersion)
        queue.enqueueBackfill(
            [
                LayoutQueue.Job(
                    id: "prepare|b1", work: .prepare(.init(item: backItem, key: key, context: context)),
                    priority: 100)
            ], generation: 1)
        queue.enqueueUrgent(
            [
                LayoutQueue.Job(
                    id: "prepare|u1",
                    work: .prepare(.init(item: urgItem, key: key, context: context)),
                    priority: 0)
            ], generation: 1)

        for _ in 0..<50 where urgentDelivered.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(urgentDelivered.withLock { $0 } == 1)
        #expect(backfillDelivered.withLock { $0 } == 0)

        queue.setBackfillPaused(false)
        queue.enqueueResumeBackfill()
        for _ in 0..<50 where backfillDelivered.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(backfillDelivered.withLock { $0 } == 1)
    }
}

private struct TopRowFill: DisplayPreparedItem {
    let size: CGSize
    init(width: CGFloat = 40, height: CGFloat) {
        self.size = CGSize(width: width, height: height)
    }
    func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 4))
    }
}

private struct DirectTextPrepared: DisplayPreparedItem {
    let layout: TextLayout
    let origin: CGPoint
    var size: CGSize {
        CGSize(
            width: max(1, ceil(origin.x + layout.size.width)),
            height: max(1, ceil(origin.y + layout.size.height)))
    }
    func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
        TextRenderer.draw(
            layout, at: origin, clip: clip, colors: displayContext.colors, in: context)
    }
}

@Suite(.serialized)
@MainActor
struct BandPlacementTests {
    // Pooled surfaces are rounded up to size buckets, so a band's bitmap is often taller than the band:
    // its top-left corner must sit at the band's top-left corner or the band's first rows are clipped.
    @Test func aBitmapTallerThanItsBandShowsFromItsTopRow() throws {
        let rect = CGRect(x: 0, y: 0, width: 40, height: 37)
        let bitmap = try #require(
            BandRasterizer.bitmap(
                BandRaster(
                    content: TopRowFill(height: 37), appearance: .fallback,
                    rect: rect, scale: 1, colorSpace: DisplayRasterizer.defaultColorSpace)))
        #expect(bitmap.surface.height > 37)
        let band = DisplayBandLayer()
        band.frame = rect
        band.show(bitmap, generation: band.generation)
        let root = CALayer()
        #if os(macOS)
            root.isGeometryFlipped = true
        #endif
        root.frame = rect
        root.addSublayer(band)
        let context = try #require(
            CGContext(
                data: nil, width: 40, height: 37, bitsPerComponent: 8, bytesPerRow: 160,
                space: DisplayRasterizer.defaultColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        root.render(in: context)
        let pixels = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
        // CGContext rows run bottom-up in memory: the band's top row is the last row.
        let topRow = (37 - 1) * 160
        #expect(pixels[topRow] > 200, "top row red \(pixels[topRow]), bottom-row red \(pixels[0])")
    }

    @Test func recycledSurfacePoolDrawsCleanPixelsWithoutGhosting() throws {
        BandRasterizer.drainSurfacePool()
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let appearance = DisplayAppearance.testAppearance
        let bandRect = CGRect(x: 0, y: 0, width: 320, height: 120)

        func makeRaster(_ text: String) -> BandRaster {
            let st = StyledText(text, font: TestFonts.body)
            let layout = TextLayoutEngine.layout(
                st, width: 300, options: TextLayoutOptions(lineSpacing: 2))
            return BandRaster(
                content: DirectTextPrepared(layout: layout, origin: CGPoint(x: 8, y: 8)),
                appearance: appearance, rect: bandRect, scale: 2,
                colorSpace: sRGB)
        }

        func readBytes(_ surface: IOSurface) -> [UInt8] {
            surface.lock(options: .readOnly, seed: nil)
            defer { surface.unlock(options: .readOnly, seed: nil) }
            let count = surface.bytesPerRow * surface.height
            return Array(
                UnsafeBufferPointer(
                    start: surface.baseAddress.assumingMemoryBound(to: UInt8.self), count: count))
        }

        let dense = try #require(
            BandRasterizer.bitmap(
                makeRaster(String(repeating: "Dense filled text across every line. ", count: 12))))
        let recycledID = dense.surface.surfaceID
        BandRasterizer.recycle([dense])

        let shortRaster = makeRaster("Hi")
        let reused = try #require(BandRasterizer.bitmap(shortRaster))
        #expect(reused.surface.surfaceID == recycledID)

        BandRasterizer.drainSurfacePool()
        let fresh = try #require(BandRasterizer.bitmap(shortRaster))
        #expect(readBytes(reused.surface) == readBytes(fresh.surface))

        // A surface is tagged with its color space, so another one's pixels would show wrong colors.
        BandRasterizer.recycle([fresh])
        let wide = BandRaster(
            content: shortRaster.content, appearance: appearance, rect: bandRect, scale: 2,
            colorSpace: try #require(CGColorSpace(name: CGColorSpace.displayP3)))
        #expect(try #require(BandRasterizer.bitmap(wide)).surface.surfaceID != fresh.surface.surfaceID)
    }

    private func fill(height: CGFloat) throws -> BandBitmap {
        struct Fill: DisplayPreparedItem {
            let size: CGSize
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
                context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
                context.fill(clip)
            }
        }
        let size = CGSize(width: 100, height: height)
        return try #require(
            BandRasterizer.bitmap(
                BandRaster(
                    content: Fill(size: size), appearance: .testAppearance, rect: CGRect(origin: .zero, size: size),
                    scale: 2, colorSpace: DisplayRasterizer.defaultColorSpace)))
    }

    /// At a fraction of a pixel, the row of pixels below a band shows too.
    @Test func theRowBelowABandIsClear() throws {
        BandRasterizer.drainSurfacePool()
        defer { BandRasterizer.drainSurfacePool() }
        let tall = try fill(height: 60)
        BandRasterizer.recycle([tall])
        let short = try fill(height: 40)
        #expect(short.surface.surfaceID == tall.surface.surfaceID)
        short.surface.lock(options: .readOnly, seed: nil)
        defer { short.surface.unlock(options: .readOnly, seed: nil) }
        let row = { UnsafeRawBufferPointer(start: short.surface.baseAddress + $0 * short.surface.bytesPerRow, count: 800) }
        #expect(row(79).contains { $0 != 0 })
        #expect(row(80).allSatisfy { $0 == 0 })
    }

    /// Finer sizes for short bands take less memory. They must not make more surfaces: the next size will do.
    @Test func aShortBandUsesASurfaceOfTheNextSize() throws {
        BandRasterizer.drainSurfacePool()
        defer { BandRasterizer.drainSurfacePool() }
        let heights: [CGFloat] = [20, 40, 90, 120]
        let bands = try heights.map(fill)
        #expect(bands.map(\.surface.height) == [64, 128, 192, 256])
        BandRasterizer.recycle([bands[1]])
        #expect(try fill(height: 20).surface.surfaceID == bands[1].surface.surfaceID)
        // Its own size comes first, and one twice as large would waste too much.
        BandRasterizer.recycle([bands[0], bands[1]])
        #expect(try fill(height: 20).surface.surfaceID == bands[0].surface.surfaceID)
        BandRasterizer.drainSurfacePool()
        BandRasterizer.recycle([bands[2]])
        #expect(try fill(height: 20).surface.surfaceID != bands[2].surface.surfaceID)
    }

    @Test func aSurfaceForAppsHasTheSizeTheyAskedFor() throws {
        let item = EmptyPreparedItem(width: 100, height: 20)
        let surface = try #require(
            DisplayRasterizer.rasterize(item, rect: CGRect(x: 0, y: 0, width: 100, height: 20), scale: 2))
        #expect(surface.width == 200 && surface.height == 40)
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

    @Test func streamedBlockShowsNewTextWithNewSize() {
        let appearance = DisplayAppearance.testAppearance
        let before = preparedParagraph("The first words", version: 0)
        let after = preparedParagraph(
            String(repeating: "the first words and many more after them ", count: 8), version: 1)
        let layer = mountedLayer(before, appearance: appearance)
        layer.frame.size.height = after.height
        layer.show(itemID: "row", entry: after, appearance: appearance, scale: 2)
        layer.drawBands(in: layer.bounds, visible: layer.bounds)
        let bands = layer.sublayers?.compactMap { $0 as? DisplayBandLayer } ?? []
        #expect(!bands.isEmpty)
        #expect(bands.allSatisfy { $0.isCurrent && $0.contents != nil })
        let expectedBounds = after.content.paintedBounds(
            in: CGSize(width: 400, height: after.height))
        #expect(expectedBounds.width <= DisplayItemLayer.bandWidth)
        #expect(expectedBounds.height <= DisplayItemLayer.bandHeight)
        #expect(bands.map(\.frame) == [expectedBounds])
    }

    private struct Painted: DisplayPreparedItem {
        let size = CGSize(width: 2_000, height: 1_500)
        var painted = CGRect(x: 30, y: 20, width: 1_700, height: 1_200)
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
        layer.drawBands(in: CGRect(x: 0, y: 600, width: 700, height: 10), visible: .null)
        #expect((layer.sublayers ?? []).count { $0 is DisplayBandLayer } == 1)
        layer.releaseBands(outside: .null)
        layer.drawBands(in: CGRect(x: 790, y: 525, width: 10, height: 10), visible: .null)  // Where four meet.
        #expect((layer.sublayers ?? []).count { $0 is DisplayBandLayer } == 4)
        layer.releaseBands(outside: CGRect(x: 100, y: 100, width: 10, height: 10))
        #expect((layer.sublayers ?? []).count { $0 is DisplayBandLayer } == 1)
    }

    @Test func bandTakesNewerBitmapOnlyAndIgnoresPreReleaseBitmaps() {
        let band = DisplayBandLayer()
        band.invalidate()
        let first = band.generation
        band.invalidate()
        band.invalidate()
        let current = band.generation
        #expect(band.wants(first))
        band.show(nil, generation: first + 1)
        #expect(!band.wants(first))
        #expect(band.wants(current))
        #expect(!band.isCurrent)

        band.release()
        #expect(!band.wants(current))
        band.invalidate()
        #expect(band.wants(band.generation))
    }

    private final class FreedThread: Sendable {
        let onMain = Mutex<Bool?>(nil)
    }

    private final class FreedMarker: Sendable {
        let thread: FreedThread
        init(_ thread: FreedThread) { self.thread = thread }
        deinit { thread.onMain.withLock { $0 = Thread.isMainThread } }
    }

    /// A background thread can take a value while this one is still handing it over, which must not end up with the last
    /// reference. That happens most when many are handed over in a row.
    @Test func handedOverValuesAreNeverFreedOnTheMainThread() {
        var onMain = 0
        for _ in 0..<100 {
            let handedOver = (0..<100).map { _ in FreedThread() }
            for (n, freed) in handedOver.enumerated() {
                let marker = FreedMarker(freed)
                if n.isMultiple(of: 2) { releaseOffMain([consume marker]) } else { releaseOffMain(consume marker) }
            }
            for freed in handedOver {
                while freed.onMain.withLock({ $0 }) == nil { usleep(1) }
                if freed.onMain.withLock({ $0 }) == true { onMain += 1 }
            }
        }
        #expect(onMain == 0)
    }

    private static let freedMarkerKey = UnsafeMutableRawPointer.allocate(
        byteCount: 1, alignment: 1)

    @Test(arguments: [false, true])
    func bandFreesOldBitmapOffMainThread(replacing: Bool) async throws {
        let raster = BandRaster(
            content: EmptyPreparedItem(), appearance: .testAppearance,
            rect: CGRect(x: 0, y: 0, width: 333, height: 333), scale: 2,
            colorSpace: DisplayRasterizer.defaultColorSpace)
        let band = DisplayBandLayer()
        defer { band.release() }
        let freed = FreedThread()
        do {
            let bitmap = try #require(BandRasterizer.bitmap(raster))
            objc_setAssociatedObject(
                bitmap.surface, Self.freedMarkerKey, FreedMarker(freed),
                .OBJC_ASSOCIATION_RETAIN)
            band.show(bitmap, generation: band.generation)
        }
        if replacing {
            band.show(BandRasterizer.bitmap(raster), generation: band.generation)
        } else {
            band.release()
        }
        for _ in 0..<200 where freed.onMain.withLock({ $0 }) == nil {
            BandRasterizer.drainSurfacePool()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(freed.onMain.withLock { $0 } == false)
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

    #if os(macOS)
        @Test func increasedContrastInvalidatesMountedBands() throws {
            let normal = DisplayAppearance.system(for: try #require(NSAppearance(named: .aqua)))
            let contrast = DisplayAppearance.system(
                for: try #require(NSAppearance(named: .accessibilityHighContrastAqua)))
            #expect(normal.isDark == contrast.isDark)
            let layout = preparedParagraph("Contrast", version: 0)
            let layer = mountedLayer(layout, appearance: normal)
            layer.show(itemID: "row", entry: layout, appearance: contrast, scale: 2)
            let bands = layer.sublayers?.compactMap { $0 as? DisplayBandLayer } ?? []
            #expect(!bands.isEmpty)
            #expect(bands.allSatisfy { !$0.isCurrent })
        }
    #endif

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

    @Test func rasterizerGuardsBadInputsPoolsUnnamedColorSpaceAndClampsPreparedRectAndTiles() {
        let prepared = EmptyPreparedItem(width: 200, height: 60)
        #expect(DisplayRasterizer.rasterize(prepared, rect: .null, scale: 2) == nil)
        #expect(DisplayRasterizer.rasterize(prepared, rect: .infinite, scale: 2) == nil)
        #expect(
            DisplayRasterizer.rasterize(
                prepared, rect: CGRect(x: 0, y: 0, width: 100, height: 40), scale: .nan) == nil)
        #expect(
            DisplayRasterizer.rasterize(
                prepared, rect: CGRect(x: 0, y: 0, width: 100, height: 40), scale: -2) == nil)

        // Unnamed ICC/calibrated color space (like macOS display profiles) still recycles surfaces in the pool.
        let unnamedCS =
            CGColorSpace(
                calibratedRGBWhitePoint: [0.9505, 1.0, 1.0890], blackPoint: nil,
                gamma: [2.2, 2.2, 2.2], matrix: nil) ?? CGColorSpaceCreateDeviceRGB()
        #expect(unnamedCS.name == nil)
        let raster = BandRaster(
            content: prepared, appearance: .testAppearance,
            rect: CGRect(x: 0, y: 0, width: 100, height: 40), scale: 2, colorSpace: unnamedCS)
        if let first = BandRasterizer.bitmap(raster) {
            let firstID = IOSurfaceGetID(first.surface)
            BandRasterizer.recycle([first])
            if let second = BandRasterizer.bitmap(raster) {
                #expect(IOSurfaceGetID(second.surface) == firstID)
                BandRasterizer.recycle([second])
            }
        }
        BandRasterizer.drainSurfacePool()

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
