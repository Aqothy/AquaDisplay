public import CoreGraphics
import CoreVideo
import Dispatch
import Foundation
public import IOSurface
import Synchronization

/// Direct access to `AquaDisplay`'s `IOSurface` tiling geometry and offscreen rasterizer.
public enum DisplayRasterizer {
    /// Maximum point dimensions (`768 x 512` pt) of a single rasterized `IOSurface` band or 2D tile.
    public static let tileSize = CGSize(
        width: DisplayItemLayer.bandWidth, height: DisplayItemLayer.bandHeight)
    /// Default sRGB color space used when no display-specific color space is available.
    public static let defaultColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func colorSpace(isWideGamut: Bool) -> CGColorSpace {
        (isWideGamut ? CGColorSpace(name: CGColorSpace.displayP3) : nil) ?? defaultColorSpace
    }

    /// Rasterizes `rect` (in `item`'s top-down coordinates) into a color-space-tagged `IOSurface` of that size.
    ///
    /// Returns `nil` if `rect` has non-positive pixel dimensions or the surface cannot be created.
    public static func rasterize(
        _ item: any DisplayPreparedItem,
        rect: CGRect,
        appearance: DisplayAppearance = .fallback,
        scale: CGFloat = 2,
        colorSpace: CGColorSpace = DisplayRasterizer.defaultColorSpace
    ) -> IOSurface? {
        BandRasterizer.bitmap(
            BandRaster(
                content: item, appearance: appearance, rect: rect, scale: scale,
                colorSpace: colorSpace), isPooled: false)?.surface
    }
}

// Hashable Sendable key for any CGColorSpace (including unnamed macOS ColorSync ICC profiles).
struct ColorSpaceKey: Hashable, @unchecked Sendable {
    let colorSpace: CGColorSpace

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.colorSpace === rhs.colorSpace || CFEqual(lhs.colorSpace, rhs.colorSpace)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(colorSpace))
    }
}

// Immutable once drawn; Core Animation composites IOSurface directly without a commit-time copy.
struct BandBitmap: @unchecked Sendable {
    let surface: IOSurface
    let colorSpaceKey: ColorSpaceKey
}

struct BandRaster: Sendable {
    let content: any DisplayPreparedItem
    let appearance: DisplayAppearance
    let rect: CGRect
    let scale: CGFloat
    let colorSpace: CGColorSpace
}

enum BandRasterizer {
    fileprivate static let pixelFormat = kCVPixelFormatType_32BGRA
    fileprivate static let bytesPerPixel = 4
    fileprivate static let bitsPerComponent = 8

    /// A surface from the pool, where it returns, can be larger than the band.
    static func bitmap(_ raster: BandRaster, isPooled: Bool = true, pool: BandSurfacePool = .shared) -> BandBitmap? {
        guard raster.scale.isFinite, raster.scale > 0,
            !raster.rect.isNull, !raster.rect.isInfinite,
            raster.rect.width.isFinite, raster.rect.height.isFinite,
            raster.rect.width > 0, raster.rect.height > 0
        else { return nil }
        let rawWidth = (raster.rect.width * raster.scale).rounded(.up)
        let rawHeight = (raster.rect.height * raster.scale).rounded(.up)
        let maxWidth = Double(IOSurfaceGetPropertyMaximum(kIOSurfaceWidth))
        let maxHeight = Double(IOSurfaceGetPropertyMaximum(kIOSurfaceHeight))
        guard rawWidth.isFinite, rawHeight.isFinite,
            rawWidth >= 1, rawHeight >= 1, rawWidth <= maxWidth, rawHeight <= maxHeight
        else { return nil }
        let width = Int(rawWidth)
        let height = Int(rawHeight)
        guard
            let acquired = isPooled
                ? pool.acquire(width: width, height: height, colorSpace: raster.colorSpace)
                : pool.makeSurface(width: width, height: height, ColorSpaceKey(colorSpace: raster.colorSpace))
        else { return nil }
        let surface = acquired.surface
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        // Fresh IOSurfaces are VM zero-filled by XNU; recycled ones carry old pixels. Only the first `height`
        // rows are drawn and shown: a surface larger than the band (size buckets) shows its top-left corner. At a
        // fraction of a pixel, the row below shows too.
        if acquired.recycled {
            memset(surface.baseAddress, 0, surface.bytesPerRow * min(height + 1, surface.height))
        }
        guard
            let context = CGContext(
                data: surface.baseAddress, width: width, height: height,
                bitsPerComponent: BandRasterizer.bitsPerComponent,
                bytesPerRow: surface.bytesPerRow, space: raster.colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.scaleBy(x: raster.scale, y: raster.scale)
        context.translateBy(x: 0, y: CGFloat(height) / raster.scale)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.translateBy(x: -raster.rect.minX, y: -raster.rect.minY)
        if let text = raster.content as? TextItem.Prepared {
            text.draw(in: context, clip: raster.rect, colors: raster.appearance.colors, isBlank: true)
        } else {
            raster.content.draw(
                in: context, clip: raster.rect,
                displayContext: DisplayContext(appearance: raster.appearance))
        }
        context.flush()
        return BandBitmap(surface: surface, colorSpaceKey: acquired.colorSpaceKey)
    }

    static func recycle(_ bitmaps: [BandBitmap], pool: BandSurfacePool = .shared) {
        pool.recycle(bitmaps)
    }

    /// Recycles `bitmaps` on a background thread, which frees those the pool turns away or evicts.
    /// Callers hand their reference over with `consume`, as with `releaseOffMain`.
    static func recycleOffMain(_ bitmaps: consuming [BandBitmap]) {
        if !bitmaps.isEmpty { offMain(consume bitmaps) { recycle($0) } }
    }

    static func drainSurfacePool() {
        BandSurfacePool.shared.drain()
    }
}

// Retired band surfaces, reused before the kernel has to create, zero-fill and later tear down new ones
// (IOSurface creation, first-touch page faults and dealloc were ~25% of band raster time on an iPhone 14).
// Sizes round up to 128 px buckets so bands of different items share surfaces, and heights up to 256 px to 64 px
// buckets, which take less memory for short rows. Bounded to 64 MB (a live resize retires and redraws every visible
// band each frame; 24 MB still created ~10x more surfaces), emptied after 2 s without traffic and on memory
// warnings; a surface the render server still reads (`isInUse`) is never handed out.
final class BandSurfacePool: @unchecked Sendable {
    static let shared = BandSurfacePool()

    private struct Entry {
        let surface: IOSurface
        let width: Int
        let height: Int
        let colorSpaceKey: ColorSpaceKey
        let bytes: Int
    }

    private struct State {
        var entries: [Entry] = []  // oldest first
        var totalBytes = 0
        var lastTraffic: ContinuousClock.Instant = .now
        var isIdleDrainScheduled = false
        var colorSpacePlists: [ColorSpaceKey: CFPropertyList] = [:]
    }

    private static let maxBytes = 64 * 1024 * 1024
    private static let idleDrainDelay: Duration = .seconds(2)
    private static let bucket = 128
    private static let shortBucket = 64
    private let state = Mutex<State>(State())

    private static func bucketed(_ pixels: Int, to bucket: Int, max maxPixels: Int) -> Int {
        min(maxPixels, (pixels + bucket - 1) / bucket * bucket)
    }

    typealias Acquired = (surface: IOSurface, recycled: Bool, colorSpaceKey: ColorSpaceKey)

    func acquire(width: Int, height: Int, colorSpace: CGColorSpace) -> Acquired? {
        let key = ColorSpaceKey(colorSpace: colorSpace)
        let isShort = height <= 2 * Self.bucket
        let width = Self.bucketed(width, to: Self.bucket, max: Int(IOSurfaceGetPropertyMaximum(kIOSurfaceWidth)))
        let height = Self.bucketed(
            height, to: isShort ? Self.shortBucket : Self.bucket, max: Int(IOSurfaceGetPropertyMaximum(kIOSurfaceHeight)))
        let hit: IOSurface? = state.withLock { st in
            func newest(height: Int) -> Int? {
                st.entries.lastIndex {
                    $0.width == width && $0.height == height
                        && $0.colorSpaceKey == key
                        && !$0.surface.isInUse
                }
            }
            // The next size will do for a short band: finer sizes would else make more surfaces.
            guard let index = newest(height: height) ?? (isShort ? newest(height: height + Self.shortBucket) : nil)
            else { return nil }
            let entry = st.entries.remove(at: index)
            st.totalBytes -= entry.bytes
            st.lastTraffic = .now
            return entry.surface
        }
        if let hit { return (hit, true, key) }
        return makeSurface(width: width, height: height, key)
    }

    func makeSurface(width: Int, height: Int, _ key: ColorSpaceKey) -> Acquired? {
        guard
            let surface = IOSurface(properties: [
                .width: width, .height: height, .bytesPerElement: BandRasterizer.bytesPerPixel,
                .pixelFormat: BandRasterizer.pixelFormat,
                .bytesPerRow: IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * BandRasterizer.bytesPerPixel),
            ])
        else { return nil }
        // Tagging lets the GPU color-match at composite time instead of Core Animation converting on Main.
        if let plist = colorSpacePropertyList(key) {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, plist)
        }
        return (surface, false, key)
    }

    func recycle(_ bitmaps: [BandBitmap]) {
        guard !bitmaps.isEmpty else { return }
        var evicted: [IOSurface] = []
        let schedulesDrain = state.withLock { st -> Bool in
            for bitmap in bitmaps {
                let bytes = bitmap.surface.allocationSize
                guard bitmap.surface.pixelFormat == BandRasterizer.pixelFormat,
                    bytes > 0, bytes <= Self.maxBytes / 2
                else {
                    evicted.append(bitmap.surface)
                    continue
                }
                st.entries.append(
                    Entry(
                        surface: bitmap.surface, width: bitmap.surface.width,
                        height: bitmap.surface.height, colorSpaceKey: bitmap.colorSpaceKey,
                        bytes: bytes))
                st.totalBytes += bytes
            }
            var dropCount = 0
            while st.totalBytes > Self.maxBytes, dropCount < st.entries.count {
                st.totalBytes -= st.entries[dropCount].bytes
                evicted.append(st.entries[dropCount].surface)
                dropCount += 1
            }
            st.entries.removeFirst(dropCount)
            st.lastTraffic = .now
            guard st.totalBytes > 0, !st.isIdleDrainScheduled else { return false }
            st.isIdleDrainScheduled = true
            return true
        }
        withExtendedLifetime(evicted) {}
        if schedulesDrain { scheduleIdleDrain() }
    }

    func drain() {
        let dropped = state.withLock { st -> [Entry] in
            st.lastTraffic = .now
            defer {
                st.entries = []
                st.totalBytes = 0
            }
            return st.entries
        }
        releaseOffMain(consume dropped)
    }

    private func scheduleIdleDrain() {
        Task.detached(priority: .utility) { [self] in
            while true {
                let (remaining, dropped): (Duration?, [Entry]) = state.withLock { st in
                    if st.totalBytes == 0 {
                        st.isIdleDrainScheduled = false
                        return (nil, [])
                    }
                    let elapsed = st.lastTraffic.duration(to: .now)
                    if elapsed >= Self.idleDrainDelay {
                        defer {
                            st.entries = []
                            st.totalBytes = 0
                            st.isIdleDrainScheduled = false
                        }
                        return (nil, st.entries)
                    }
                    return (Self.idleDrainDelay - elapsed, [])
                }
                withExtendedLifetime(dropped) {}
                guard let remaining else { return }
                try? await Task.sleep(for: remaining)
            }
        }
    }

    private func colorSpacePropertyList(_ key: ColorSpaceKey) -> CFPropertyList? {
        state.withLock { st in
            if let cached = st.colorSpacePlists[key] { return cached }
            let plist = key.colorSpace.copyPropertyList()
            st.colorSpacePlists[key] = plist
            return plist
        }
    }
}

@MainActor
final class FrameBandDraws {
    private var bands: [(band: DisplayBandLayer, generation: Int)] = []
    private var rasters: [BandRaster] = []

    func add(_ band: DisplayBandLayer, _ raster: BandRaster) {
        bands.append((band, band.generation))
        rasters.append(raster)
    }

    func draw() {
        guard !rasters.isEmpty else { return }
        let bitmaps = concurrentMap(rasters) { BandRasterizer.bitmap($0) }
        var skipped: [BandBitmap] = []
        for (index, entry) in bands.enumerated() {
            if entry.band.generation == entry.generation {
                entry.band.show(bitmaps[index], generation: entry.generation)
            } else if let bitmap = bitmaps[index] {
                skipped.append(bitmap)
            }
        }
        BandRasterizer.recycleOffMain(consume skipped)
        bands.removeAll(keepingCapacity: true)
        rasters.removeAll(keepingCapacity: true)
    }
}
