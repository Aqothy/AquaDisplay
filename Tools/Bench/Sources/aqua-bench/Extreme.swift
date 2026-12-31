import CoreGraphics
import Foundation

@testable import AquaDisplay
@testable import AquaText

/// Sizes far past a normal document, where an O(n) step per frame would show, and an idle one, where
/// any work at all is waste. Each number is per operation, frame included.
@MainActor func runExtreme() async {
    func open(_ items: [any DisplayItem], pinned: Bool = false) async -> (DisplayController, BenchHost) {
        let host = BenchHost(width: 800, height: 900)
        let c = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: pinned ? .bottomPinned : .default))
        c.setItems(items)
        c.attach(host)
        await settle(c, host)
        return (c, host)
    }
    func each(_ name: String, _ count: Int, _ body: (Int) -> Void) {
        report(name, (0..<count).map { n in time { body(n) } })
    }
    let many = (0..<100_000).map { TextItem(id: "r\($0)", text: "row \($0) with a few words") as any DisplayItem }

    var opens: [Double] = []
    for _ in 0..<5 {
        let start = ContinuousClock.now
        let (c, host) = await open(many)
        opens.append(Double((ContinuousClock.now - start) / .microseconds(1)) / 1e3)
        c.detach(host)
    }
    report("extreme: open 100k rows until settled", opens)

    let (c, host) = await open(many, pinned: true)
    each("extreme: 100k rows, stream into the last", 300) { n in
        c.updateItems([(c.items.count - 1, TextItem(id: "r99999", text: "tail " + String(repeating: "word ", count: n)))])
        host.frame(c)
    }
    await settle(c, host)
    host.scroll(to: 500_000, c)
    await settle(c, host)
    each("extreme: 100k rows, insert at the top", 300) { n in
        c.replaceItems(0..<0, with: [TextItem(id: "new\(n)", text: "older row \(n)")])
        host.frame(c)
    }
    await settle(c, host)
    each("extreme: 100k rows, edit every 100th at once", 20) { n in
        c.updateItems(stride(from: 0, to: 100_000, by: 100).map { ($0, TextItem(id: c.items[$0].id, text: "edit \(n)")) })
        host.frame(c)
    }
    await settle(c, host)
    each("extreme: 100k rows, scroll", 200) { n in host.scroll(to: 500_000 + CGFloat(n) * 40, c) }
    await settle(c, host)
    host.scroll(to: 500_000, c)
    await settle(c, host)
    c.selectAll()
    each("extreme: 100k rows selected, scroll", 200) { n in host.scroll(to: 500_000 + CGFloat(n) * 40, c) }
    each("extreme: 100k rows selected, insert at the top", 50) { n in
        c.replaceItems(0..<0, with: [TextItem(id: "sel\(n)", text: "older row \(n)")])
        host.frame(c)
    }
    c.setSelection(nil)
    await settle(c, host)

    // Idle: a settled document asks for no frames, so the process should use no CPU.
    var before = rusage()
    getrusage(RUSAGE_SELF, &before)
    var ticks = 0
    for _ in 0..<4 {
        try? await Task.sleep(for: .milliseconds(500))
        if host.needsFrameUpdates { ticks += 1 }
    }
    var after = rusage()
    getrusage(RUSAGE_SELF, &after)
    func cpu(_ usage: rusage) -> Double {
        Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1e3
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e3
    }
    print(String(format: "%-44@ %10.3f ms CPU in 2 s, frames asked for at %d of 4 looks", "extreme: idle at 100k rows" as NSString, cpu(after) - cpu(before), ticks))
    c.detach(host)

    // One message of a megabyte that keeps growing, in prose and in one unbroken paragraph.
    for (name, unit) in [("lines", "Some words of prose in a line that wraps at this width.\n"), ("one paragraph", "words of prose ")] {
        var text = String(repeating: unit, count: 1_000_000 / unit.utf8.count)
        let (c, host) = await open([TextItem(id: "big", text: text)], pinned: true)
        each("extreme: stream into 1 MB, \(name)", 60) { n in
            text += "token\(n) "
            c.updateItems([(0, TextItem(id: "big", text: text))])
            host.frame(c)
        }
        await settle(c, host)
        each("extreme: resize 1 MB, \(name)", 20) { n in
            host.viewport = DisplayViewport(size: CGSize(width: 600 + CGFloat(n) * 10, height: 900))
            c.viewportDidChange()
            host.frame(c)
        }
        c.detach(host)
    }
}
