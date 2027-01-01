import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import Synchronization
import UniformTypeIdentifiers

@testable import AquaDisplay

/// Answers every request from memory, as a warm cache does.
private final class WarmProvider: DisplayImageProvider {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
    @MainActor func cachedImage(for request: DisplayImageRequest) -> CGImage? { image }
    func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage? { image }
}

/// Loads nothing until it is cancelled, as a stalled network does.
private final class StalledProvider: DisplayImageProvider {
    @MainActor func cachedImage(for request: DisplayImageRequest) -> CGImage? { nil }
    func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage? {
        try? await Task.sleep(for: .seconds(60))
        return nil
    }
}

/// An item with many pictures, as a rendered document or a gallery in one row.
private struct Album: DisplayItem, Equatable {
    let id: String
    let count: Int
    var rowHeight: CGFloat = 300
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: CGFloat(count) * rowHeight)
    }
    func prepare(for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?)
        -> any DisplayPreparedItem
    { Prepared(size: estimatedSize(for: constraint, context: context), album: self) }

    struct Prepared: ImagePreparedItem {
        let size: CGSize
        let album: Album
        func paintedBounds(in itemSize: CGSize) -> CGRect { .zero }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
        func imageSlots() -> [DisplayImageSlot] {
            (0..<album.count).map {
                DisplayImageSlot(
                    id: "\($0)",
                    frame: CGRect(
                        x: 0, y: CGFloat($0) * album.rowHeight, width: size.width, height: album.rowHeight - 10),
                    source: .key(DisplayImageKey("\(album.id)/\($0)")))
            }
        }
    }
}

/// A picture that compresses like a photo.
private func photo(width: Int, height: Int) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: DisplayRasterizer.defaultColorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    let pixels = context.data!.assumingMemoryBound(to: UInt32.self)
    var noise: UInt32 = 1
    for y in 0..<height {
        for x in 0..<width {
            noise = noise &* 1_664_525 &+ 1_013_904_223
            let grain = Int(noise >> 28)
            let (r, g, b) = (x * 200 / width + grain, y * 200 / height + grain, (x + y) / 8 % 200 + grain)
            pixels[y * width + x] = UInt32(r << 16 | g << 8 | b)
        }
    }
    return context.makeImage()!
}

private func encoded(_ image: CGImage, _ type: UTType) -> Data {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    CGImageDestinationFinalize(destination)
    return data as Data
}

private func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return Double(info.phys_footprint) / 1_048_576
}

@MainActor private func open(
    _ items: [any DisplayItem], _ provider: (any DisplayImageProvider)?, width: CGFloat = 800
) async -> (DisplayController, BenchHost) {
    let host = BenchHost(width: width, height: 900)
    host.mounter.setImageProvider(provider)
    let c = DisplayController()
    c.setItems(items)
    c.attach(host)
    await settle(c, host)
    return (c, host)
}

/// Half a screen per frame, top to bottom.
@MainActor private func readThrough(_ c: DisplayController, _ host: BenchHost) -> Double {
    time {
        var top: CGFloat = 0
        while top < host.documentHeight {
            host.scroll(to: top, c)
            top += 450
        }
    }
}

@MainActor private func imageLayers(_ host: BenchHost) -> [DisplayImageLayer] {
    (host.container.sublayers ?? []).flatMap { $0.sublayers ?? [] }.compactMap { $0 as? DisplayImageLayer }
}

@MainActor func runImages() async {
    let picture = DisplayImageDecoder.prepareForDisplay(photo(width: 800, height: 600))
    let rounds = 4
    var samples: [String: [Double]] = [:]
    var order: [String] = []
    func note(_ name: String, _ value: Double) {
        if samples[name] == nil { order.append(name) }
        samples[name, default: []].append(value)
    }

    // 1. Placing: rows of pictures against rows of text, and what a provider costs a list without any.
    let feeds: [(String, [any DisplayItem], (any DisplayImageProvider)?)] = [
        (
            "pictures",
            (0..<2000).map {
                ImageItem(
                    id: "p\($0)", source: .key(DisplayImageKey("https://example.com/photo/\($0).jpg")), sizing: .aspectRatio(4),
                    cornerRadius: 8)
            }, WarmProvider(picture)
        ),
        ("text", (0..<2000).map { TextItem(id: "t\($0)", text: prose($0)) }, nil),
        ("text with a provider", (0..<2000).map { TextItem(id: "t\($0)", text: prose($0)) }, WarmProvider(picture)),
        (
            "stalled pictures",
            (0..<2000).map {
                ImageItem(id: "p\($0)", source: .key(DisplayImageKey("https://example.com/photo/\($0).jpg")), sizing: .aspectRatio(4))
            }, StalledProvider()
        ),
    ]
    for (name, items, provider) in feeds {
        let (c, host) = await open(items, provider)
        for _ in 0..<rounds { note("images: read 2000 rows, \(name)", readThrough(c, host)) }
        host.scroll(to: 9000, c)
        for _ in 0..<rounds {
            note(
                "images: 1000 placements in place, \(name)",
                time {
                    for _ in 0..<1000 {
                        host.needsPlacement = true
                        host.frame(c)
                    }
                })
        }
        c.detach(host)
        host.mounter.imageHost.tearDown()
    }

    // 2. Decoding a photo.
    let large = photo(width: 4032, height: 3024)
    let small = photo(width: 800, height: 600)
    let files: [(String, Data, CGSize)] = [
        ("12 MP JPEG to 800", encoded(large, .jpeg), CGSize(width: 800, height: 600)),
        ("12 MP JPEG to 160", encoded(large, .jpeg), CGSize(width: 160, height: 120)),
        ("12 MP HEIC to 800", encoded(large, .heic), CGSize(width: 800, height: 600)),
        ("800 px JPEG as is", encoded(small, .jpeg), CGSize(width: 800, height: 600)),
        ("800 px PNG as is", encoded(small, .png), CGSize(width: 800, height: 600)),
    ]
    for (name, data, size) in files {
        let request = DisplayImageRequest(key: "x", targetPixelSize: size, scale: 2)
        for _ in 0..<rounds {
            note("images: decode \(name)", time { _ = try? DisplayImageDecoder.decode(data: data, for: request) })
        }
    }
    let raw = photo(width: 1600, height: 1200)
    for _ in 0..<rounds {
        note("images: prepareForDisplay 1600x1200", time { _ = DisplayImageDecoder.prepareForDisplay(raw) })
    }

    // 3. Photos on disk: how long after a fling the last screen shows, and how long text waits meanwhile.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aqua-bench-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = files[0].1
    let urls = (0..<400).map { folder.appendingPathComponent("\($0).jpg") }
    for url in urls { try? file.write(to: url) }
    let photos = urls.indices.map { ImageItem(id: "f\($0)", source: .key(DisplayImageKey("f/\($0)")), sizing: .aspectRatio(2)) }
    for _ in 0..<3 {
        let (c, host) = await open(photos, Photos(urls))
        for frame in 0..<120 {
            host.scroll(to: CGFloat(frame) * 1200, c)
            try? await Task.sleep(for: .milliseconds(8))
        }
        let start = ContinuousClock.now
        func waiting() -> Bool {
            imageLayers(host).contains { layer in
                guard let row = layer.superlayer?.frame, row.intersects(host.visibleRect) else { return false }
                return layer.contents == nil
            }
        }
        while waiting() { try? await Task.sleep(for: .microseconds(500)) }
        note("images: photos shown after a fling", (ContinuousClock.now - start) / .milliseconds(1))
        c.detach(host)
        host.mounter.imageHost.tearDown()
        try? await Task.sleep(for: .milliseconds(500))
    }
    for _ in 0..<5 {
        // Forty photos in view at once, as in a grid, then background work of the kind text needs.
        let start = ContinuousClock.now
        let (c, host) = await open([Album(id: "grid", count: 40, rowHeight: 22)], Photos(urls), width: 400)
        try? await Task.sleep(for: .milliseconds(5))
        let textStart = ContinuousClock.now
        await Task.detached(priority: .userInitiated) {
            _ = TextItem(id: "t", text: prose(7)).prepare(
                for: DisplaySizeConstraint(width: 600), context: DisplayContext(), previous: nil)
        }.value
        note("images: text layout behind 40 decodes", (ContinuousClock.now - textStart) / .milliseconds(1))
        while imageLayers(host).count < 40 || imageLayers(host).contains(where: { $0.contents == nil }) {
            try? await Task.sleep(for: .microseconds(500))
        }
        note("images: 40 photos shown", (ContinuousClock.now - start) / .milliseconds(1))
        c.detach(host)
        host.mounter.imageHost.tearDown()
    }

    // 4. One row with many pictures: what it holds, and what placing it costs.
    do {
        let before = footprintMB()
        let (c, host) = await open([Album(id: "album", count: 100)], Photos(urls))
        let start = ContinuousClock.now
        while imageLayers(host).contains(where: { layer in
            layer.contents == nil && layer.frame.intersects(host.visibleRect)
        }) || imageLayers(host).isEmpty { try? await Task.sleep(for: .milliseconds(1)) }
        note("images: first screen of a 100-picture row", (ContinuousClock.now - start) / .milliseconds(1))
        try? await Task.sleep(for: .milliseconds(2500))
        print(String(format: "100-picture row: %d layers, %.0f MB", imageLayers(host).count, footprintMB() - before))
        for _ in 0..<rounds {
            note(
                "images: 1000 placements of a 100-picture row",
                time {
                    for _ in 0..<1000 {
                        host.needsPlacement = true
                        host.frame(c)
                    }
                })
        }
        c.detach(host)
        host.mounter.imageHost.tearDown()
    }
    for name in order { report(name, samples[name] ?? []) }

    // 5. The memory cache.
    let cache = DisplayImageCache(maxBytes: 64 * 1024 * 1024)
    let thumb = photo(width: 40, height: 40)
    let requests = (0..<20_000).map {
        DisplayImageRequest(
            key: DisplayImageKey("https://example.com/avatar/\($0).jpg"),
            targetPixelSize: CGSize(width: 40, height: 40), scale: 2)
    }
    var next = 0
    measure("cache insert, full, 10k thumbnails", iterations: 20_000) {
        cache.insert(thumb, for: requests[next % requests.count])
        next += 1
    }
    cache.removeAll()
    for request in requests.prefix(5000) { cache.insert(thumb, for: request) }
    measure("cache hit, 5k thumbnails", iterations: 20_000) {
        _ = cache.image(for: requests[next % 5000])
        next += 1
    }
}

/// Decodes photos on disk, and keeps those near the view.
private final class Photos: DisplayImageProvider {
    private let urls: [URL]
    private let cache = DisplayImageCache()

    init(_ urls: [URL]) { self.urls = urls }

    @MainActor func cachedImage(for request: DisplayImageRequest) -> CGImage? { cache.image(for: request) }

    func loadImage(for request: DisplayImageRequest, priority: DisplayImagePriority) async -> CGImage? {
        let index = Int(request.key.rawValue.split(separator: "/").last ?? "") ?? 0
        guard let data = try? Data(contentsOf: urls[index % urls.count], options: .mappedIfSafe),
            let image = try? DisplayImageDecoder.decode(data: data, for: request)
        else { return nil }
        cache.insert(image, for: request)
        return image
    }
}
