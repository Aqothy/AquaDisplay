import AquaText
public import CoreGraphics
import CoreVideo
import Foundation
public import IOSurface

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
        BandRaster(content: item, appearance: appearance, rect: rect, scale: scale, colorSpace: colorSpace).draw()?.surface
    }
}

/// A bitmap that nobody changes any more. Core Animation shows it without a copy.
struct BandBitmap: @unchecked Sendable {
    let surface: IOSurface
}

/// What a band shows.
struct BandRaster: Sendable {
    let content: any DisplayPreparedItem
    let appearance: DisplayAppearance
    let rect: CGRect
    let scale: CGFloat
    let colorSpace: CGColorSpace

    func draw() -> BandBitmap? {
        let width = (rect.width * scale).rounded(.up)
        let height = (rect.height * scale).rounded(.up)
        guard (1...CGFloat(IOSurfaceGetPropertyMaximum(kIOSurfaceWidth))).contains(width),
            (1...CGFloat(IOSurfaceGetPropertyMaximum(kIOSurfaceHeight))).contains(height),
            let surface = IOSurface(properties: [
                .width: Int(width), .height: Int(height), .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA,
            ])
        else { return nil }
        // With its color space, the GPU converts the colors, instead of Core Animation on the main thread.
        if let space = colorSpace.copyPropertyList() { IOSurfaceSetValue(surface, kIOSurfaceColorSpace, space) }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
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
        return BandBitmap(surface: surface)
    }
}

/// Draws the bands of a frame that are in view, on every core and before the frame shows.
@MainActor
final class FrameBandDraws {
    private var bands: [(layer: DisplayBandLayer, raster: BandRaster)] = []

    func add(_ band: DisplayBandLayer, _ raster: BandRaster) { bands.append((band, raster)) }

    func draw() {
        let bitmaps = concurrentMap(bands.map(\.raster)) { $0.draw() }
        for (band, bitmap) in zip(bands, bitmaps) { band.layer.show(bitmap) }
        bands = []
    }
}

/// Draws bands that aren't in view yet in the background, the nearest first.
@MainActor
final class RasterQueue {
    static let shared = RasterQueue()

    private struct Job {
        weak var band: DisplayBandLayer?
        let generation: Int
        let raster: BandRaster
        let distance: CGFloat
        @MainActor var isWanted: Bool { band?.generation == generation && band?.isCurrent == false }
    }

    private var waiting: [Job] = []
    private var drawing: [Job] = []

    func submit(_ band: DisplayBandLayer, _ raster: BandRaster, distance: CGFloat) {
        band.isPending = true
        waiting.append(Job(band: band, generation: band.generation, raster: raster, distance: distance))
        drawNearest()
    }

    private func drawNearest() {
        guard drawing.isEmpty else { return }
        waiting = waiting.filter(\.isWanted).sorted { $0.distance < $1.distance }
        drawing = Array(waiting.prefix(DisplayConfiguration.defaultConcurrency))
        waiting.removeFirst(drawing.count)
        let rasters = drawing.map(\.raster)
        guard !rasters.isEmpty else { return }
        Task {
            let bitmaps = await Task.detached(priority: .userInitiated) { concurrentMap(rasters) { $0.draw() } }.value
            for (job, bitmap) in zip(drawing, bitmaps) where job.isWanted { job.band?.show(bitmap) }
            drawing = []
            drawNearest()
        }
    }
}
