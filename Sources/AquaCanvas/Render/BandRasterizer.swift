import CoreGraphics
import Dispatch
import Foundation
import IOSurface

// Immutable once drawn; Core Animation composites IOSurface directly without a commit-time copy.
public struct BandBitmap: @unchecked Sendable {
    public let surface: IOSurface

    public init(surface: IOSurface) {
        self.surface = surface
    }
}

public struct BandRaster: Sendable {
    public let content: any CanvasPreparedItem
    public let palette: TextPalette
    public let drawsScrollableRegion: Bool
    public let rect: CGRect
    public let scale: CGFloat
    public let colorSpace: CGColorSpace

    public init(
        content: any CanvasPreparedItem,
        palette: TextPalette,
        drawsScrollableRegion: Bool,
        rect: CGRect,
        scale: CGFloat,
        colorSpace: CGColorSpace
    ) {
        self.content = content
        self.palette = palette
        self.drawsScrollableRegion = drawsScrollableRegion
        self.rect = rect
        self.scale = scale
        self.colorSpace = colorSpace
    }
}

public enum BandRasterizer {
    private static let pixelFormat: UInt32 = 0x4247_5241  // 'BGRA'

    public static func bitmap(_ raster: BandRaster) -> BandBitmap? {
        let width = Int((raster.rect.width * raster.scale).rounded(.up))
        let height = Int((raster.rect.height * raster.scale).rounded(.up))
        guard width > 0, height > 0,
            let surface = IOSurface(properties: [
                .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: pixelFormat,
                .bytesPerRow: IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4),
            ])
        else { return nil }
        // Tagging lets the GPU color-match at composite time instead of Core Animation converting on Main.
        if let space = raster.colorSpace.copyPropertyList() {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, space)
        }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard
            let context = CGContext(
                data: surface.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: surface.bytesPerRow, space: raster.colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        // Fresh IOSurfaces are VM zero-filled by XNU; skip CGContextClearRect to avoid faulting untouched pages.
        context.scaleBy(x: raster.scale, y: raster.scale)
        context.translateBy(x: 0, y: CGFloat(height) / raster.scale)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.translateBy(x: -raster.rect.minX, y: -raster.rect.minY)
        raster.content.draw(
            in: context, clip: raster.rect, palette: raster.palette,
            drawsScrollableRegion: raster.drawsScrollableRegion)
        context.flush()
        return BandBitmap(surface: surface)
    }
}

@MainActor
final class FrameBandDraws {
    private var bands: [(band: CanvasBandLayer, generation: Int)] = []
    private var rasters: [BandRaster] = []

    func add(_ band: CanvasBandLayer, _ raster: BandRaster) {
        bands.append((band, band.generation))
        rasters.append(raster)
    }

    func draw() {
        guard !rasters.isEmpty else { return }
        var bitmaps = [BandBitmap?](repeating: nil, count: rasters.count)
        if rasters.count == 1 {
            bitmaps[0] = BandRasterizer.bitmap(rasters[0])
        } else {
            let rasters = rasters
            bitmaps.withUnsafeMutableBufferPointer { buffer in
                nonisolated(unsafe) let out = buffer
                DispatchQueue.concurrentPerform(iterations: rasters.count) { out[$0] = BandRasterizer.bitmap(rasters[$0]) }
            }
        }
        for (index, entry) in bands.enumerated() where entry.band.generation == entry.generation {
            entry.band.show(bitmaps[index], generation: entry.generation)
        }
        bands.removeAll(keepingCapacity: true)
        rasters.removeAll(keepingCapacity: true)
    }
}
