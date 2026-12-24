import AppKit
import AquaDisplay

/// Opens a Markdown document of many megabytes in a window, sweeps and jumps through all of it, resizes it, lets it rest,
/// and prints what each part took. Blocks become styled text only when they are shown, as in an app that opens a file.
@MainActor final class LongDocument: NSObject {
    private let list = Window(size: CGSize(width: 1120, height: 760))
    private let markdown: Markdown
    private let megabytes: Int
    private var phase: (seconds: Double, step: (Double) -> Void, end: CheckedContinuation<Void, Never>)?
    private var start = 0.0
    private var last = 0.0
    private var work: [Double] = []
    private var late = 0
    private var incomplete = 0

    init(megabytes: Int) {
        self.megabytes = megabytes
        markdown = Markdown(bytes: megabytes * 1_000_000)
    }

    func run() async -> [String] {
        let (controller, document, clip) = (list.controller, list.document, list.scrollView.contentView)
        list.window.appearance = NSAppearance(named: .darkAqua)
        document.tracksPlacementMetrics = true
        let (before, opened) = (footprint(), CACurrentMediaTime())
        await withCheckedContinuation { shown in
            controller.onDidShow = { shown.resume() }
            controller.setItems(markdown.blocks.indices.map { MarkdownBlock(markdown: markdown, index: $0) })
            list.showUnseen()
            list.scrollView.layoutSubtreeIfNeeded()
        }
        controller.onDidShow = nil
        list.window.displayIfNeeded()
        print(
            "\(megabytes) MB, \(markdown.blocks.count) blocks: first frame after "
                + String(format: "%.1f ms", (CACurrentMediaTime() - opened) * 1000))

        let link = list.scrollView.displayLink(target: self, selector: #selector(frame))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        func scroll(to part: Double) {
            clip.scroll(to: CGPoint(x: 0, y: (part * (document.frame.height - clip.bounds.height)).rounded()))
            list.scrollView.reflectScrolledClipView(clip)
        }
        await play("sweep", 1.5) { scroll(to: 0.5 - 0.5 * cos($0 * 4.2)) }
        // Thirty places a second, as when the scroller is dragged about.
        await play("jumps", 0.75) { scroll(to: (Double(Int($0 * 30)) * 0.618).truncatingRemainder(dividingBy: 1)) }
        await play("resize", 1.85) { [list] in
            list.window.setContentSize(CGSize(width: (1130 - 310 * cos($0 * 3.4)).rounded(), height: 760))
        }
        link.invalidate()
        await pause(2_000)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let seconds = [usage.ru_utime, usage.ru_stime].reduce(0) { $0 + Double($1.tv_sec) + Double($1.tv_usec) / 1e6 }
        print(String(format: "at rest %.1f MB more than before opening, %.1f s of CPU time in all", footprint() - before, seconds))
        return incomplete == 0 ? [] : ["\(incomplete) frames showed old or misplaced rows"]
    }

    private func play(_ name: String, _ seconds: Double, _ step: @escaping (Double) -> Void) async {
        (work, late, start, last) = ([], 0, 0, 0)
        await withCheckedContinuation { phase = (seconds, step, $0) }
        work.sort()
        print(
            String(
                format: "%@: %d frames, %d late, work of the median %.1f ms, of the 95th percentile %.1f ms", name, work.count,
                late, work[work.count / 2], work[work.count * 95 / 100]))
    }

    @objc private func frame(_ link: CADisplayLink) {
        guard let phase else { return }
        let now = CACurrentMediaTime()
        if start == 0 { start = now } else if link.timestamp - last > 1.5 * link.duration { late += 1 }
        last = link.timestamp
        guard now - start < phase.seconds else {
            self.phase = nil
            phase.end.resume()
            return
        }
        phase.step(now - start)
        list.scrollView.layoutSubtreeIfNeeded()
        list.window.displayIfNeeded()
        work.append((CACurrentMediaTime() - now) * 1000)
        let metrics = list.document.placementMetrics
        if metrics.staleVisibleItems > 0 || metrics.misplacedItems > 0 { incomplete += 1 }
    }

    private func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return Double(info.phys_footprint) / 1_048_576
    }
}
