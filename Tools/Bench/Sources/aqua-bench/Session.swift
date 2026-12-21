import CoreGraphics
import Foundation
import QuartzCore

@testable import AquaDisplay
@testable import AquaText

/// A headless host that places items with the real mounter on every frame, as the platform hosts do.
@MainActor final class BenchHost: DisplayViewportHost {
    var viewport: DisplayViewport?
    var viewportTop: CGFloat = 0
    var scale: CGFloat = 2
    var documentHeight: CGFloat = 0
    var isContentVisible = false
    var needsFrameUpdates = false
    var needsPlacement = false
    var inLiveResize = false
    var isLiveScrolling = false
    var deliversFrameTicks = true
    var animatesJumps = false
    let container = CALayer()
    lazy var mounter = DisplayItemMounter(container: container)

    init(width: CGFloat, height: CGFloat) { viewport = DisplayViewport(size: CGSize(width: width, height: height)) }

    func setDocumentHeight(_ height: CGFloat) { documentHeight = height }
    func setViewportTop(_ top: CGFloat) {
        viewportTop = min(max(0, top), max(0, documentHeight - (viewport?.visibleHeight ?? 0)))
    }
    func setContentVisible(_ visible: Bool) { isContentVisible = visible }
    func setNeedsItemPlacement() { needsPlacement = true }
    func setNeedsFrameUpdates(_ needed: Bool) { needsFrameUpdates = needed }
    func setNeedsSelectionDisplay() {}
    func selectedTextWillChange() {}
    func selectedTextDidChange() {}

    var visibleRect: CGRect { CGRect(x: 0, y: viewportTop, width: viewport!.size.width, height: viewport!.size.height) }

    func frame(_ c: DisplayController) {
        if needsFrameUpdates { c.frameDidTick() }
        guard needsPlacement || mounter.needsPlacement(visible: visibleRect), !c.isUpdating, c.itemWidth > 0 else { return }
        needsPlacement = false
        mounter.invalidate()
        if isContentVisible { c.ensureVisibleItemsReady(in: visibleRect) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mounter.place(
            c, visible: visibleRect, documentWidth: viewport!.size.width, appearance: c.appearance, scale: scale,
            showsContent: isContentVisible)
        CATransaction.commit()
    }

    func scroll(to top: CGFloat, _ c: DisplayController) {
        setViewportTop(top)
        c.viewportDidChange()
        frame(c)
    }
}

private func prose(_ n: Int) -> String {
    let words = ["layout", "the", "quick", "brown", "fox", "(see", "note)", "12.5%", "https://example.com/x", "jumps", "café", "👍🏽"]
    return (0..<(40 + n % 160)).map { words[($0 &* 7 &+ n) % words.count] }.joined(separator: " ")
}

/// Frame ticks and short sleeps until the controller is revealed and its background work is done.
@MainActor private func settle(_ c: DisplayController, _ host: BenchHost) async {
    let deadline = ContinuousClock.now + .seconds(30)
    var quiet = 0
    while ContinuousClock.now < deadline {
        host.frame(c)
        var backfillIdle = false
        if case .idle = c.backfill { backfillIdle = true }
        let idle =
            !c.isAwaitingInitialAlignment && backfillIdle && c.activity == .idle
            && c.layoutInbox.state.withLock { $0.items.isEmpty } && !c.hasPendingInboxDrain
        quiet = idle ? quiet + 1 : 0
        if quiet > 3 { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    print("settle timed out")
}

@MainActor private func time(_ body: () -> Void) -> Double {
    let start = ContinuousClock.now
    body()
    let d = ContinuousClock.now - start
    return Double(d.components.seconds) * 1e3 + Double(d.components.attoseconds) / 1e15
}

@MainActor private func report(_ name: String, _ samples: [Double]) {
    let sorted = samples.sorted()
    print(String(format: "%-44@ %10.3f ms  (min %.3f)", name as NSString, sorted[sorted.count / 2], sorted[0]))
}

@MainActor func runSession() async {
    let rounds = 7
    var reveal: [Double] = [], settleAll: [Double] = [], scroll: [Double] = [], stream: [Double] = []
    var relayout: [Double] = [], selectCopy: [Double] = []
    for _ in 0..<rounds {
        let host = BenchHost(width: 800, height: 900)
        let c = DisplayController()
        let items = (0..<3000).map { TextItem(id: "r\($0)", text: prose($0)) as any DisplayItem }
        let start = ContinuousClock.now
        c.setItems(items)
        c.attach(host)
        while c.isAwaitingInitialAlignment {
            host.frame(c)
            try? await Task.sleep(for: .microseconds(200))
        }
        reveal.append(Double((ContinuousClock.now - start).components.attoseconds) / 1e15
            + Double((ContinuousClock.now - start).components.seconds) * 1e3)
        await settle(c, host)
        settleAll.append(Double((ContinuousClock.now - start).components.attoseconds) / 1e15
            + Double((ContinuousClock.now - start).components.seconds) * 1e3)

        // Reading: half a screen per frame, top to bottom, placing and drawing as a host does.
        scroll.append(time {
            var top: CGFloat = 0
            while top < host.documentHeight {
                host.scroll(to: top, c)
                top += 450
            }
        })

        // Streaming: the last row grows every frame; a new row arrives every tenth.
        stream.append(time {
            var text = prose(1)
            for n in 0..<300 {
                text += " token\(n)"
                if n % 10 == 0 {
                    c.replaceItems(c.items.count..<c.items.count, with: [TextItem(id: "s\(n)", text: text)])
                } else {
                    c.updateItems([(c.items.count - 1, TextItem(id: c.items[c.items.count - 1].id, text: text))])
                }
                host.frame(c)
            }
        })
        await settle(c, host)

        // Layout and width changes, each followed by a frame.
        relayout.append(time {
            for n in 0..<10 {
                c.setLayout(ListLayout(horizontalPadding: n % 2 == 0 ? 24 : 0))
                host.frame(c)
                host.viewport = DisplayViewport(size: CGSize(width: n % 2 == 0 ? 700 : 800, height: 900))
                c.viewportDidChange()
                host.frame(c)
            }
        })
        await settle(c, host)

        selectCopy.append(time {
            c.selectAll()
            _ = c.selectedText()
            c.setSelection(nil)
        })
        c.detach(host)
    }
    report("session: reveal 3000 rows", reveal)
    report("session: reveal + background settle", settleAll)
    report("session: scroll through, place each frame", scroll)
    report("session: stream 300 updates", stream)
    report("session: 10 layout + 10 width changes", relayout)
    report("session: select all + copy", selectCopy)
}
