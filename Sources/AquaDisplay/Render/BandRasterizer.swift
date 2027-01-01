import AquaText
public import CoreGraphics
import CoreVideo
import Foundation
public import IOSurface
import Synchronization

/// Draws items into bitmaps, as the list does.
public enum DisplayRasterizer {
    /// The most that one bitmap of an item shows, in points.
    public static let tileSize = CGSize(
        width: DisplayItemLayer.bandWidth, height: DisplayItemLayer.bandHeight)
    /// For when that of the screen isn't known.
    public static let defaultColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func colorSpace(isWideGamut: Bool) -> CGColorSpace {
        (isWideGamut ? CGColorSpace(name: CGColorSpace.displayP3) : nil) ?? defaultColorSpace
    }

    /// Draws `rect` of `item`, whose y increases downward.
    ///
    /// Returns `nil` if there are no pixels in `rect`, or more than a bitmap can have.
    public static func rasterize(
        _ item: any DisplayPreparedItem,
        rect: CGRect,
        appearance: DisplayAppearance = .fallback,
        scale: CGFloat = 2,
        colorSpace: CGColorSpace = DisplayRasterizer.defaultColorSpace
    ) -> IOSurface? {
        BandRaster(content: item, appearance: appearance, rect: rect, scale: scale, colorSpace: colorSpace).draw(reusing: nil)?.surface
    }
}

/// A bitmap that nobody changes while a band has it. Core Animation shows it without a copy.
struct BandBitmap: @unchecked Sendable {
    let surface: IOSurface
    let colorSpace: CGColorSpace

    init?(width: Int, height: Int, _ colorSpace: CGColorSpace) {
        guard
            let surface = IOSurface(properties: [
                .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA,
            ])
        else { return nil }
        // With its color space, the GPU converts the colors, instead of Core Animation on the main thread.
        if let space = colorSpace.copyPropertyList() { IOSurfaceSetValue(surface, kIOSurfaceColorSpace, space) }
        (self.surface, self.colorSpace) = (surface, colorSpace)
    }
}

/// Bitmaps that no band shows any more, for the next ones. The system fills the memory of new ones with zeros, which
/// takes a third of the energy that an app needs to scroll.
final class SpareBitmaps: Sendable {
    static let shared = SpareBitmaps()

    /// With half of it, dragging the scroller of a large window takes a fourth more energy, and with twice as much, 7 %
    /// less.
    private static let maxBytes = 64 << 20
    private static let maxAge: Duration = .milliseconds(500)
    /// The width and height of bitmaps are multiples of this many pixels, so that rows of about one size share them.
    static let sizeStep = 128

    private struct State {
        var bitmaps: [(bitmap: BandBitmap, added: ContinuousClock.Instant)] = []
        var bytes = 0
        var isSweeping = false
    }
    private let state = Mutex(State())

    /// Frees those that nobody took for a while. Without this, a scroll fills `maxBytes` with sizes that no band needs.
    func add(_ bitmap: BandBitmap, at now: ContinuousClock.Instant = .now) {
        let (evicted, startSweep) = state.withLock { state -> ([BandBitmap], Bool) in
            state.bitmaps.append((bitmap, now))
            state.bytes += bitmap.surface.allocationSize
            let evicted = Self.dropOld(from: &state, before: now - Self.maxAge, limit: Self.maxBytes)
            let startSweep = !state.isSweeping && !state.bitmaps.isEmpty
            if startSweep { state.isSweeping = true }
            return (evicted, startSweep)
        }
        if !evicted.isEmpty { Task.detached(priority: .utility) { _ = evicted } }
        guard startSweep else { return }
        Task.detached(priority: .utility) { [weak self] in
            while let next = self?.nextExpiry() {
                try? await Task.sleep(until: next)
                let expired = self?.state.withLock { Self.dropOld(from: &$0, before: .now - Self.maxAge, limit: Self.maxBytes) }
                _ = expired
            }
        }
    }

    private func nextExpiry() -> ContinuousClock.Instant? {
        state.withLock { state in
            if let oldest = state.bitmaps.first { return oldest.added + Self.maxAge }
            state.isSweeping = false
            return nil
        }
    }

    private static func dropOld(from state: inout State, before cutoff: ContinuousClock.Instant, limit: Int) -> [BandBitmap] {
        var evicted: [BandBitmap] = []
        while let oldest = state.bitmaps.first, state.bytes > limit || oldest.added <= cutoff {
            let old = state.bitmaps.removeFirst().bitmap
            state.bytes -= old.surface.allocationSize
            evicted.append(old)
        }
        return evicted
    }

    func removeAll() {
        let evicted = state.withLock { state -> [BandBitmap] in
            state.bytes = 0
            return exchange(&state.bitmaps, with: []).map(\.bitmap)
        }
        if !evicted.isEmpty { Task.detached(priority: .utility) { _ = evicted } }
    }

    /// A spare one that the window server doesn't show any more. What it showed is still in it.
    func take(width: Int, height: Int, _ colorSpace: CGColorSpace) -> BandBitmap? {
        state.withLock { state in
            state.bitmaps.lastIndex {
                $0.bitmap.surface.width == width && $0.bitmap.surface.height == height && $0.bitmap.colorSpace == colorSpace
                    && !$0.bitmap.surface.isInUse
            }.map { index in
                let bitmap = state.bitmaps.remove(at: index).bitmap
                state.bytes -= bitmap.surface.allocationSize
                return bitmap
            }
        }
    }
}

/// What a band shows.
struct BandRaster: Sendable {
    let content: any DisplayPreparedItem
    let appearance: DisplayAppearance
    let rect: CGRect
    let scale: CGFloat
    let colorSpace: CGColorSpace

    /// With spare bitmaps, the result can be larger than `rect`, which is at its top left.
    func draw(reusing spare: SpareBitmaps? = .shared) -> BandBitmap? {
        let width = (rect.width * scale).rounded(.up)
        let height = (rect.height * scale).rounded(.up)
        guard (1...CGFloat(IOSurfaceGetPropertyMaximum(kIOSurfaceWidth))).contains(width),
            (1...CGFloat(IOSurfaceGetPropertyMaximum(kIOSurfaceHeight))).contains(height)
        else { return nil }
        let step = spare == nil ? 1 : SpareBitmaps.sizeStep
        let (fullWidth, fullHeight) = ((Int(width) + step - 1) / step * step, (Int(height) + step - 1) / step * step)
        let used = spare?.take(width: fullWidth, height: fullHeight, colorSpace)
        guard let bitmap = used ?? BandBitmap(width: fullWidth, height: fullHeight, colorSpace) else { return nil }
        let surface = bitmap.surface
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        // At a fraction of a pixel, the row below shows too.
        if used != nil { memset(surface.baseAddress, 0, surface.bytesPerRow * min(Int(height) + 1, fullHeight)) }
        guard
            let context = CGContext(
                data: surface.baseAddress, width: Int(width), height: Int(height), bitsPerComponent: 8,
                bytesPerRow: surface.bytesPerRow, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -rect.minX, y: -height / scale - rect.minY)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        if let text = content as? TextItem.Prepared {
            text.draw(in: context, clip: rect, colors: appearance.colors, isBlank: true)
        } else {
            content.draw(in: context, clip: rect, displayContext: DisplayContext(appearance: appearance))
        }
        context.flush()
        return bitmap
    }
}

/// Draws the bands of a frame that are in view, on every core and before the frame shows.
@MainActor
final class FrameBandDraws {
    private var bands: [(layer: DisplayBandLayer, raster: BandRaster)] = []

    func add(_ band: DisplayBandLayer, _ raster: BandRaster) { bands.append((band, raster)) }

    /// Those that aren't drawn at `end` are drawn in the background, before any that are out of view.
    func draw(until end: DispatchTime = .distantFuture) {
        guard !bands.isEmpty else { return }
        let bitmaps = concurrentMap(bands.map(\.raster), until: end) { .now() < end } _: { $0.draw() } late: { _, _ in }
        for (band, bitmap) in zip(bands, bitmaps) {
            if let bitmap { band.layer.show(bitmap) } else { RasterQueue.shared.submit(band.layer, band.raster, distance: 0) }
        }
        bands = []
    }
}

/// Draws bands that aren't in view yet in the background, the nearest first.
@MainActor
final class RasterQueue {
    static let shared = RasterQueue()

    private let spare: SpareBitmaps
    init(spare: SpareBitmaps = .shared) { self.spare = spare }

    private struct Job {
        weak var band: DisplayBandLayer?
        let generation: Int
        let raster: BandRaster
        let distance: CGFloat
        @MainActor var isWanted: Bool { band?.generation == generation && band?.isCurrent == false }
    }

    private var waiting: [Job] = []
    private var drawing: [Job] = []
    /// Whether something near the view may not be drawn yet.
    var isDrawing: Bool { !drawing.isEmpty }

    func submit(_ band: DisplayBandLayer, _ raster: BandRaster, distance: CGFloat) {
        band.isPending = true
        waiting.append(Job(band: band, generation: band.generation, raster: raster, distance: distance))
        drawNearest()
    }

    private func drawNearest() {
        guard drawing.isEmpty else { return }
        // A band that is late is asked for again in each frame.
        var bands: Set<DisplayBandLayer?> = []
        waiting = waiting.filter(\.isWanted).sorted { $0.distance < $1.distance }.filter { bands.insert($0.band).inserted }
        drawing = Array(waiting.prefix(DisplayConfiguration.defaultConcurrency))
        waiting.removeFirst(drawing.count)
        let rasters = drawing.map(\.raster)
        guard !rasters.isEmpty else { return }
        let spare = spare
        Task {
            let bitmaps = await Task.detached(priority: .userInitiated) { concurrentMap(rasters) { $0.draw(reusing: spare) } }.value
            for (job, bitmap) in zip(drawing, bitmaps) {
                if job.isWanted { job.band?.show(bitmap) } else if let bitmap { spare.add(bitmap) }
            }
            drawing = []
            drawNearest()
        }
    }
}
