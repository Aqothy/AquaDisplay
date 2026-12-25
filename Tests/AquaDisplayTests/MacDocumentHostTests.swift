#if os(macOS)
    import AppKit
    import AquaText
    import CoreGraphics
    import Foundation
    import Synchronization
    import Testing
    @testable import AquaDisplay

    @MainActor
    private final class RecordingOverlayProvider: DisplayOverlayProvider {
        var createdCount = 0
        var reusedCount = 0
        var configured: [String: String] = [:]

        func makeOverlayView(reuseIdentifier: String) -> DisplayPlatformView {
            createdCount += 1
            return NSButton()
        }

        func configureOverlayView(
            _ view: DisplayPlatformView, for slot: DisplayOverlaySlot
        ) {
            if let button = view as? NSButton, let label = slot.payload as? String {
                button.title = label
                configured[slot.id] = label
            }
        }

        func prepareOverlayViewForReuse(_ view: DisplayPlatformView, reuseIdentifier: String) {
            reusedCount += 1
            if let button = view as? NSButton { button.title = "" }
        }
    }

    /// An item VoiceOver reads, carrying one overlay button as a code block carries its copy button.
    private struct AccessibleOverlayItem: AccessibleDisplayItem, Equatable {
        let id: String
        let height: CGFloat
        let buttonTops: [CGFloat]

        init(id: String, height: CGFloat, buttonTops: [CGFloat]? = nil) {
            (self.id, self.height, self.buttonTops) = (id, height, buttonTops ?? [height - 30])
        }

        func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
            CGSize(width: constraint.width, height: height)
        }

        func prepare(
            for constraint: DisplaySizeConstraint, context: DisplayContext,
            previous: DisplayPreviousPrepared?
        ) -> any DisplayPreparedItem {
            OverlayTestItem.Prepared(
                size: CGSize(width: constraint.width, height: height),
                slots: buttonTops.enumerated().map { index, top in
                    DisplayOverlaySlot(
                        id: "\(id) \(index)", reuseIdentifier: "badge",
                        frame: CGRect(x: 8 + CGFloat(index) * 56, y: top, width: 48, height: 24), payload: "Copy \(id)")
                })
        }

        func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
            DisplayAccessibilityDescriptor(label: "Message \(id)")
        }
    }

    @MainActor
    struct MacDocumentHostTests {
        private func makeHostedView(
            controller: DisplayController, size: NSSize = NSSize(width: 720, height: 480)
        ) -> (window: NSWindow, scrollView: NSScrollView, document: DisplayDocumentView) {
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let scrollView = NSScrollView()
            scrollView.frame = NSRect(origin: .zero, size: size)
            scrollView.hasVerticalScroller = true
            let document = DisplayDocumentView(controller: controller)
            document.overlayHost.isVoiceOverOn = { false }
            scrollView.documentView = document
            window.contentView = scrollView
            window.layoutIfNeeded()
            return (window, scrollView, document)
        }

        @Test func initialAlignmentLandsOnEndAndShows() {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 680, horizontalPadding: 16),
                laysOutItems: false,
                scrollBehavior: .bottomPinned)
            let controller = DisplayController(configuration: config)
            let items = (0..<30).map { TestTextItem(id: "m\($0)", text: "Message \($0)") }
            controller.setItems(
                items,
                measuredSizes: Dictionary(
                    uniqueKeysWithValues: items.map { ($0.id, CGSize(width: 680, height: 60)) }))
            let (window, _, document) = makeHostedView(controller: controller)
            withExtendedLifetime(window) {
                #expect(document.alphaValue == 1)
                #expect(abs(document.viewportTop - (1_800 - 480)) < 1)
            }
        }

        /// AppKit asks for content before it says that the view scrolled. The rows there then move the view a bit, as
        /// they turn out taller than estimated, and the reader's scroll must not get lost in that.
        @Test func scrollingToRowsOfOtherHeightsIsStillAScroll() async throws {
            let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .bottomPinned))
            controller.setItems(
                (0..<400).map { TextItem(id: "m\($0)", text: String(repeating: "\($0) words\n", count: 1 + $0 % 9)) },
                measuredSizes: Dictionary(
                    uniqueKeysWithValues: (0..<380).map { ("m\($0)", CGSize(width: 720, height: 11)) }))
            var scrolls: [ScrollFollowPolicy.ReaderScroll] = []
            controller.onReaderScroll = { scrolls.append($0) }
            let (window, scrollView, document) = makeHostedView(controller: controller)
            for _ in 0..<200 where document.alphaValue < 1 { try await Task.sleep(for: .milliseconds(10)) }
            withExtendedLifetime(window) {
                #expect(controller.follow.isFollowing)
                // As AppKit does in a window on screen.
                let clip = scrollView.contentView
                clip.postsBoundsChangedNotifications = false
                clip.scroll(to: NSPoint(x: 0, y: 1_500))
                document.prepareContent(in: clip.documentVisibleRect)
                clip.postsBoundsChangedNotifications = true
                #expect(scrolls.count == 1)
                #expect(!controller.follow.isFollowing)
                #expect(controller.activity != .idle)
            }
        }

        /// The frame after a jump lays out the rows in view itself.
        @Test func jumpsLayOutEachRowOnce() async throws {
            let laidOut = Mutex<[String: Int]>([:])
            struct Counted: DisplayItem {
                let id: String
                let count: @Sendable (String) -> Void
                func isContentEqual(to other: any DisplayItem) -> Bool { id == other.id }
                func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                    CGSize(width: constraint.width, height: 20)
                }
                func prepare(
                    for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
                ) -> any DisplayPreparedItem {
                    count(id)
                    return TextItem(id: id, text: id, options: TextLayoutOptions(fixedLineHeight: 20))
                        .prepare(for: constraint, context: context, previous: previous)
                }
            }
            let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .default))
            controller.setItems(
                (0..<5_000).map { Counted(id: "m\($0)") { id in laidOut.withLock { $0[id, default: 0] += 1 } } })
            let (window, scrollView, document) = makeHostedView(controller: controller)
            for _ in 0..<200 where controller.isAwaitingInitialAlignment { try await Task.sleep(for: .milliseconds(10)) }
            for _ in 0..<200 where controller.backfill != .idle { try await Task.sleep(for: .milliseconds(10)) }
            laidOut.withLock { $0 = [:] }
            for step in 1...30 {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: step * 2_000))
                document.layoutSubtreeIfNeeded()
                await controller.queue.drainMailbox()
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(laidOut.withLock { $0.filter { $0.value > 1 } }.isEmpty)
            withExtendedLifetime(window) {}
        }

        /// Rows beyond the view are drawn ahead of a scroll, but not while the reader jumps around, as the next jump
        /// would leave them behind.
        @Test func jumpsDrawOnlyWhatShows() async throws {
            let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .default))
            controller.setItems((0..<400).map { TextItem(id: "m\($0)", text: "Message \($0)") })
            let (window, scrollView, document) = makeHostedView(controller: controller)
            for _ in 0..<200 where controller.isAwaitingInitialAlignment { try await Task.sleep(for: .milliseconds(10)) }
            func hidden() -> Int {
                let layers = document.subviews.first { $0 is DisplayItemsView }?.layer?.sublayers ?? []
                return layers.count { !$0.isHidden && !$0.frame.intersects(scrollView.documentVisibleRect) }
            }
            func scroll(to top: CGFloat) {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: top))
                document.layoutSubtreeIfNeeded()
            }
            withExtendedLifetime(window) {
                for (index, item) in controller.items.enumerated() {
                    let key = controller.currentKey(forItemAt: index)
                    let content = item.prepare(for: key.constraint, context: controller.context, previous: nil)
                    controller.storePreparedItem(PreparedEntry(itemID: item.id, key: key, content: content))
                }
                for top in [5_500, 4_000, 2_500, 1_000] as [CGFloat] {
                    scroll(to: top)
                    #expect(hidden() == 0)
                }
                // Reading on from there.
                scroll(to: controller.viewportTop + 100)
                #expect(hidden() > 0)
                // Resting there.
                scroll(to: 5_500)
                #expect(hidden() == 0)
                for _ in 0..<DisplayController.quietFramesToResume { controller.frameDidTick() }
                document.layoutSubtreeIfNeeded()
                #expect(hidden() > 0)
            }
        }

        /// A size change from outside a layout pass (a background result, a stream) moves the scroll
        /// position and document at once; Core Animation commits those at the end of the run loop
        /// pass, before AppKit's next layout, so the item layers must move in the same pass.
        @Test func sizeChangesPlaceItemLayersInTheSamePass() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 680, horizontalPadding: 16), scrollBehavior: .bottomPinned)
            let controller = DisplayController(configuration: config)
            controller.setItems((0..<30).map { TestTextItem(id: "m\($0)", text: "Message \($0)") })
            let (window, _, document) = makeHostedView(controller: controller)
            func mounted() -> [DisplayItemLayer] {
                (document.subviews.first { $0 is DisplayItemsView }?.layer?.sublayers ?? [])
                    .compactMap { $0 as? DisplayItemLayer }.filter { !$0.isHidden }
            }
            for _ in 0..<200 where mounted().isEmpty || controller.activity != .idle {
                try await Task.sleep(for: .milliseconds(10))
            }
            try withExtendedLifetime(window) {
                let before = try #require(mounted().first { $0.itemID == "m29" }).frame
                controller.setSizes(["m28": CGSize(width: 680, height: 90), "m29": CGSize(width: 680, height: 140)])
                let layers = mounted()
                #expect(layers.contains { $0.itemID == "m29" && $0.frame != before })
                for layer in layers {
                    let index = try #require(layer.itemID.flatMap { controller.itemIndex.index(for: $0) })
                    #expect(layer.frame == controller.layout.frame(forItemAt: index))
                }
            }
        }

        /// `replaceItems` outside `updating {}` must land its selection edit before synchronous
        /// placement runs `ensureVisibleItemsReady` (which can splice in an expanded placeholder).
        @Test func replaceItemsWithVisiblePlaceholderPreservesLandedSelection() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 680, horizontalPadding: 16),
                laysOutItems: true,
                scrollBehavior: .default)
            let controller = DisplayController(configuration: config)
            controller.setItems([
                TestTextItem(id: "a", text: "hello world"),
                TestTextItem(id: "m", text: "middle"),
                TestTextItem(id: "b", text: "trailing"),
            ])
            let (window, _, document) = makeHostedView(controller: controller)
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            withExtendedLifetime(window) {
                document.needsLayout = true
                document.layoutSubtreeIfNeeded()
                controller.setSelection(
                    DisplaySelection(
                        anchor: TextPosition(itemID: "a", offset: 8),
                        focus: TextPosition(itemID: "m", offset: 4)))
                let placeholder = LazyPlaceholderItem(
                    id: "m", groupID: "m", sourceText: "middle", expandedParts: ["middle"])
                controller.replaceItems(
                    0..<2,
                    with: [
                        TestTextItem(id: "a", text: "hi"),
                        placeholder,
                    ])
                // "hello world" (offset 8) shortened to "hi" must land at offset 1, and "m"
                // expands to "m#0" keeping offset 4 — not resurrecting the stale pre-splice offset 8.
                #expect(
                    controller.selection
                        == DisplaySelection(
                            anchor: TextPosition(itemID: "a", offset: 1),
                            focus: TextPosition(itemID: "m#0", offset: 4)))
                #expect(controller.selectedText() == "i\nmidd")
            }
        }

        /// Replacing a visible item on macOS places (and synchronously prepares) it before
        /// scheduling off-main work, so the visible item is prepared once, not twice.
        @Test func replaceItemsPreparesVisibleItemOnceOnMacOS() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 640, horizontalPadding: 16),
                laysOutItems: true,
                scrollBehavior: .default)
            let controller = DisplayController(configuration: config)
            controller.setItems([TestTextItem(id: "a", text: "initial")])
            let (window, _, document) = makeHostedView(controller: controller)
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            document.needsLayout = true
            document.layoutSubtreeIfNeeded()
            let gate = Gate(isOpen: true)
            controller.replaceItems(0..<1, with: [GatedItem(id: "b", height: 60, gate: gate)])
            try await Task.sleep(for: .milliseconds(50))
            withExtendedLifetime(window) {
                #expect(gate.runs == 1)
            }
        }

        @Test func scrollableRegionKeepsSidewaysOffsetAcrossRemounts() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 400, horizontalPadding: 16),
                laysOutItems: true,
                scrollBehavior: .default)
            let controller = DisplayController(configuration: config)
            let longLine = String(
                repeating: "let value = compute(alpha, beta, gamma) + ", count: 20)
            let items: [any DisplayItem] =
                [WideCodeTestItem(id: "code", code: longLine)]
                + (0..<60).map { TestTextItem(id: "t\($0)", text: "Filler line \($0)") }
            controller.setItems(items)
            let (window, scrollView, document) = makeHostedView(
                controller: controller, size: NSSize(width: 500, height: 400))
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            try withExtendedLifetime(window) {
                #expect(!controller.isAwaitingInitialAlignment)
                document.needsLayout = true
                document.layoutSubtreeIfNeeded()
                let scroller = try #require(document.scrollableRegions["code"])
                scroller.contentView.scroll(to: NSPoint(x: 180, y: 0))
                scroller.reflectScrolledClipView(scroller.contentView)
                #expect(abs((controller.scrollableRegionOffsets["code"] ?? 0) - 180) < 2)

                let bottom = max(0, document.frame.height - scrollView.contentSize.height)
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: bottom))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                document.layoutSubtreeIfNeeded()
                #expect(document.scrollableRegions["code"] == nil)

                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
                document.layoutSubtreeIfNeeded()
                #expect(abs((document.scrollableRegions["code"]?.scrollX ?? 0) - 180) < 2)
            }
        }

        /// Runs the main run loop in its default mode, as the app's event loop does between events.
        private func runDefaultMode(seconds: TimeInterval) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
        }

        /// A click in the scroller's paging area posts `willStartLiveScroll`, but AppKit hands
        /// the matching `didEndLiveScroll` to the page scroll's animation, which never posts it.
        /// The live scroll must still end once the click's tracking returns.
        @Test func scrollerPagingClickEndsLiveScroll() async throws {
            let controller = DisplayController()
            controller.setItems((0..<200).map { TestTextItem(id: "m\($0)", text: "Message \($0)") })
            let (window, scrollView, document) = makeHostedView(controller: controller)
            scrollView.scrollerStyle = .legacy
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            let began = Mutex(0)
            let ended = Mutex(0)
            let observers = [
                NotificationCenter.default.addObserver(
                    forName: NSScrollView.willStartLiveScrollNotification, object: scrollView,
                    queue: nil
                ) { _ in began.withLock { $0 += 1 } },
                NotificationCenter.default.addObserver(
                    forName: NSScrollView.didEndLiveScrollNotification, object: scrollView,
                    queue: nil
                ) { _ in ended.withLock { $0 += 1 } },
            ]
            defer { observers.forEach(NotificationCenter.default.removeObserver) }
            let scroller = try #require(scrollView.verticalScroller)
            // A track click pages unless "Jump to the spot that's clicked" is on, which drags the
            // knob until a real mouse-up. Page here whatever the user chose, without writing it.
            // AppKit reads the setting once per process: keep this the only test clicking a scroller.
            let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.setVolatileDomain(
                arguments.merging(["AppleScrollerPagingBehavior": false]) { $1 },
                forName: UserDefaults.argumentDomain)
            defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
            // Below the knob, which rests at the top.
            let pagingArea = NSPoint(x: scroller.bounds.midX, y: scroller.bounds.maxY - 4)
            let press = try #require(
                NSEvent.mouseEvent(
                    with: .leftMouseDown, location: scroller.convert(pagingArea, to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            // The scroller would page until the real mouse, held down elsewhere, comes up over it.
            while NSEvent.pressedMouseButtons != 0 { try await Task.sleep(for: .milliseconds(10)) }
            let top = document.viewportTop
            // The window is offscreen, so hand the press to the scroller as its window would.
            scroller.mouseDown(with: press)
            runDefaultMode(seconds: 0.5)
            withExtendedLifetime(window) {
                #expect(document.viewportTop > top)
                #expect(began.withLock { $0 } > 0)
                #expect(ended.withLock { $0 } == 0)
                #expect(!document.isLiveScrolling)
            }
        }

        /// A scroller that still reports the part it tracked, as AppKit's do after a knob drag.
        private final class KnobDraggedScroller: NSScroller {
            override var hitPart: NSScroller.Part { .knobSlot }
        }

        /// After a drag of the scroller's knob, a trackpad gesture's live scroll still lasts until
        /// AppKit ends it, keeping its rubber band while content changes.
        @Test func gestureAfterAKnobDragLastsUntilItsEnd() throws {
            let controller = DisplayController()
            let (window, scrollView, document) = makeHostedView(controller: controller)
            scrollView.verticalScroller = KnobDraggedScroller()
            // AppKit starts a gesture's live scroll as it handles the gesture's first event.
            let wheel = try #require(
                CGEvent(
                    scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 4, wheel2: 0,
                    wheel3: 0
                ).flatMap(NSEvent.init(cgEvent:)))
            document.currentEvent = { wheel }
            NotificationCenter.default.post(
                name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
            runDefaultMode(seconds: 0.05)
            withExtendedLifetime(window) { #expect(document.isLiveScrolling) }
            NotificationCenter.default.post(
                name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
            #expect(!document.isLiveScrolling)
        }

        /// A trackpad gesture's live scroll lasts until AppKit ends it, however long the fingers rest.
        @Test func gestureLiveScrollLastsUntilItsEnd() {
            let controller = DisplayController()
            let (window, scrollView, document) = makeHostedView(controller: controller)
            NotificationCenter.default.post(
                name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
            runDefaultMode(seconds: 0.05)
            withExtendedLifetime(window) { #expect(document.isLiveScrolling) }
            NotificationCenter.default.post(
                name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
            #expect(!document.isLiveScrolling)
        }

        /// Thirty 60-point messages, following the end, in a live scroll whose rubber band
        /// `stretch(to:)` moves the clip bounds as AppKit's does, past the range
        /// constrainBoundsRect allows.
        private func makeLiveScrollAtEnd() -> (
            window: NSWindow, controller: DisplayController, document: DisplayDocumentView,
            stretch: (CGFloat) -> Void, endLiveScroll: () -> Void
        ) {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 680, horizontalPadding: 16),
                laysOutItems: false,
                scrollBehavior: .bottomPinned)
            let controller = DisplayController(configuration: config)
            let items = (0..<30).map { TestTextItem(id: "m\($0)", text: "Message \($0)") }
            controller.setItems(
                items,
                measuredSizes: Dictionary(
                    uniqueKeysWithValues: items.map { ($0.id, CGSize(width: 680, height: 60)) }))
            let (window, scrollView, document) = makeHostedView(controller: controller)
            let clip = scrollView.contentView
            NotificationCenter.default.post(
                name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
            return (
                window, controller, document,
                { top in
                    clip.scroll(to: NSPoint(x: 0, y: top - clip.contentInsets.top))
                    scrollView.reflectScrolledClipView(clip)
                },
                {
                    NotificationCenter.default.post(
                        name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
                }
            )
        }

        /// A gesture's rubber band holds the view past an edge, and its next event puts it back as
        /// far past: content arriving in between keeps the view there, or each line shows twice.
        @Test func contentChangesKeepTheRubberBandsStretch() {
            let (window, controller, document, stretch, endLiveScroll) = makeLiveScrollAtEnd()
            func endTop() -> CGFloat { document.viewport.map { controller.endTop($0) } ?? 0 }
            withExtendedLifetime(window) {
                stretch(endTop() + 40)
                controller.setSizes(["m29": CGSize(width: 680, height: 90)])
                #expect(controller.follow.isFollowing)
                #expect(abs(document.viewportTop - (endTop() + 40)) < 0.5)
                endLiveScroll()

                document.setViewportTop(0)
                controller.viewportDidChange()
                NotificationCenter.default.post(
                    name: NSScrollView.willStartLiveScrollNotification,
                    object: document.enclosingScrollView)
                stretch(-30)
                controller.setSizes(["m29": CGSize(width: 680, height: 120)])
                #expect(!controller.follow.isFollowing)
                #expect(abs(document.viewportTop + 30) < 0.5)
                endLiveScroll()
            }
        }

        /// AppKit's rubber band settles on the end as it was a frame earlier: when the document
        /// grew in between, that's short of the end, and the reader didn't leave it.
        @Test func rubberBandSettlingShortOfAGrownEndKeepsFollowing() {
            let (window, controller, document, stretch, endLiveScroll) = makeLiveScrollAtEnd()
            func endTop() -> CGFloat { document.viewport.map { controller.endTop($0) } ?? 0 }
            withExtendedLifetime(window) {
                stretch(endTop() + 1)
                let staleEnd = endTop()
                controller.setSizes(["m29": CGSize(width: 680, height: 80)])
                stretch(staleEnd)
                endLiveScroll()
                #expect(controller.follow.isFollowing)
                #expect(abs(document.viewportTop - endTop()) < 0.5)
            }
        }

        /// While a selection drag rests, every tick extends the selection to what lies under the
        /// pointer, as in browsers and text views: text streamed in under a resting pointer joins
        /// the selection without moving the mouse.
        @Test func dragTickSelectsTextStreamedUnderARestingPointer() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 500, horizontalPadding: 16),
                laysOutItems: true,
                scrollBehavior: .default)
            let controller = DisplayController(configuration: config)
            controller.setItems([
                TestTextItem(id: "a", text: "Hello AquaDisplay"),
                TestTextItem(id: "b", text: "Second line"),
            ])
            let (window, _, document) = makeHostedView(controller: controller)
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            let anchor = DisplaySelection(caret: TextPosition(itemID: "a", offset: 0))
            controller.dragAnchor = anchor
            defer { controller.dragAnchor = nil }
            controller.setSelection(
                DisplaySelection(anchor: anchor.anchor, focus: TextPosition(itemID: "b", offset: 11)))
            // Inside the view, below the last line (window coordinates start at the bottom).
            let pointer = try #require(
                NSEvent.mouseEvent(
                    with: .leftMouseDragged, location: NSPoint(x: 200, y: 40), modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: 1, pressure: 1))
            let streamed = "Second line, and the words streamed after it"
            controller.setItems([
                TestTextItem(id: "a", text: "Hello AquaDisplay"),
                TestTextItem(id: "b", text: streamed),
            ])
            let end = TextPosition(itemID: "b", offset: streamed.utf16.count)
            for _ in 0..<100 where controller.selection?.focus != end {
                document.dragTick(anchor, granularity: .character, pointer: pointer)
                try await Task.sleep(for: .milliseconds(10))
            }
            withExtendedLifetime(window) { #expect(controller.selection?.focus == end) }
        }

        /// VoiceOver reads the items in order, each followed by its overlay as in a table row,
        /// scrolls each element into view as it reaches it, and finds the elements' frames where
        /// the view has moved them.
        @Test func voiceOverElementsReadInOrderAndScrollIntoView() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 400, horizontalPadding: 16), laysOutItems: true,
                scrollBehavior: .default)
            let controller = DisplayController(configuration: config)
            controller.setItems((0..<40).map { AccessibleOverlayItem(id: "o\($0)", height: 60) })
            let provider = RecordingOverlayProvider()
            let (window, scrollView, document) = makeHostedView(
                controller: controller, size: NSSize(width: 500, height: 300))
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            document.overlayProvider = provider
            document.needsLayout = true
            document.layoutSubtreeIfNeeded()
            let documentFrame: (Any) -> CGRect = { child in
                let screen = (child as? any NSAccessibilityProtocol)?.accessibilityFrame() ?? .null
                return document.convert(window.convertFromScreen(screen), from: nil)
            }
            let children = try #require(document.accessibilityChildren())
            let elements = children.compactMap { $0 as? DisplayAccessibilityElement }
            #expect(elements.first?.accessibilityValue() as? String == "Message o0")
            #expect(!(children[1] is DisplayAccessibilityElement))
            // AppKit gives a button a point more on each side.
            #expect(documentFrame(children[0]).maxY <= documentFrame(children[1]).minY + 1)
            let tops = children.map(documentFrame).map(\.minY)
            #expect(tops == tops.sorted())
            #expect(elements.allSatisfy { $0.accessibilityParent() as? DisplayDocumentView === document })

            let last = try #require(elements.last)
            let lastFrame = documentFrame(last)
            #expect(!scrollView.contentView.documentVisibleRect.contains(lastFrame))
            let scrollToVisible = try #require(last.onScrollToVisible)
            scrollToVisible()
            #expect(scrollView.contentView.documentVisibleRect.contains(lastFrame))
            #expect(documentFrame(last) == lastFrame)
            withExtendedLifetime(window) {}
        }

        /// VoiceOver moves through elements in navigation order. With an item taller than the view, the order AppKit
        /// works out from frames puts the next item's controls before it.
        @Test func voiceOverMovesInReadingOrderPastATallItem() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 400, horizontalPadding: 16), laysOutItems: true,
                scrollBehavior: .default)
            let controller = DisplayController(configuration: config)
            controller.setItems(
                [60, 900, 60, 60].enumerated().map { AccessibleOverlayItem(id: "o\($0)", height: $1) })
            let (window, _, document) = makeHostedView(
                controller: controller, size: NSSize(width: 500, height: 300))
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            document.overlayProvider = RecordingOverlayProvider()
            document.needsLayout = true
            document.layoutSubtreeIfNeeded()
            let reading = try #require(document.accessibilityChildren()).map { $0 as AnyObject }
            let order = try #require(document.accessibilityChildrenInNavigationOrder()).map { $0 as AnyObject }
            #expect(order.elementsEqual(reading, by: ===))
            let labels = order.map { child -> String in
                if let element = child as? DisplayAccessibilityElement {
                    return element.accessibilityValue() as? String ?? ""
                }
                return (child as? NSButtonCell)?.title ?? String(describing: type(of: child))
            }
            #expect(
                labels == [
                    "Message o0", "Copy o0", "Message o1", "Copy o1", "Message o2",
                ])
            withExtendedLifetime(window) {}
        }

        /// VoiceOver goes by where elements are, and reads what is inside one before it. So a row must not contain its
        /// buttons, wherever they are, but still be as large as they allow.
        @Test(arguments: 0..<20) func rowsDoNotContainTheirButtonsForVoiceOver(seed: UInt64) async throws {
            var rng = TestRNG(seed: seed)
            var items: [AccessibleOverlayItem] = []
            for index in 0..<6 {
                let height: CGFloat = rng.pick([50, 90, 700])
                let tops: [CGFloat] = [0, 6, height / 2, height - 30, height - 24]
                let buttonTops = (0..<rng.int(in: 0..<4)).map { _ in rng.pick(tops) }
                items.append(AccessibleOverlayItem(id: "o\(index)", height: height, buttonTops: buttonTops))
            }
            let controller = DisplayController(configuration: DisplayConfiguration(layout: ListLayout(maxWidth: 400)))
            controller.setItems(items)
            let (window, _, document) = makeHostedView(controller: controller, size: NSSize(width: 500, height: 3_000))
            for _ in 0..<80 where controller.isAwaitingInitialAlignment { try await Task.sleep(for: .milliseconds(10)) }
            document.overlayProvider = RecordingOverlayProvider()
            document.needsLayout = true
            document.layoutSubtreeIfNeeded()
            let children = try #require(document.accessibilityChildren())
            let rows = children.compactMap { $0 as? DisplayAccessibilityElement }
            #expect(children.count == items.count + items.reduce(0) { $0 + $1.buttonTops.count })
            for (index, item) in items.enumerated() {
                let row = try #require(rows.first { $0.accessibilityValue() as? String == "Message \(item.id)" })
                let frame = document.convert(window.convertFromScreen(row.accessibilityFrame()), from: nil)
                    .offsetBy(dx: 0, dy: -controller.layout.frame(forItemAt: index).minY)
                var (longest, free) = (0, 0)
                for y in 0..<Int(item.height) {
                    let hasButton = item.buttonTops.contains { Int($0) <= y && y < Int($0) + 24 }
                    let isInRow = Int(frame.minY) <= y && y < Int(frame.maxY)
                    #expect(!(hasButton && isInRow) || frame.height == item.height, "\(item) \(frame)")
                    free = hasButton ? 0 : free + 1
                    longest = max(longest, free)
                }
                // Buttons all the way down leave nothing to choose from.
                #expect(Int(frame.height) == (longest == 0 ? Int(item.height) : longest), "\(item) \(frame)")
            }
        }

        /// VoiceOver scrolls to an element that can't scroll itself, such as a host's button
        /// overlay, from where it sits in the scroll view's contents. Those must be the whole
        /// document, not the elements listed near the view, in any scroll view an app uses.
        @Test func voiceOverSeesTheWholeDocumentAsTheScrollViewsContents() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 400, horizontalPadding: 16), laysOutItems: true,
                scrollBehavior: .default)
            let controller = DisplayController(configuration: config)
            controller.setItems((0..<200).map { AccessibleOverlayItem(id: "o\($0)", height: 60) })
            let (window, scrollView, document) = makeHostedView(
                controller: controller, size: NSSize(width: 500, height: 300))
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            let contents = try #require(scrollView.accessibilityContents())
            #expect(contents.count == 1)
            #expect(contents.first as? DisplayDocumentView === document)
            let frame = try #require(contents.first as? any NSAccessibilityProtocol).accessibilityFrame()
            #expect(frame.height == document.frame.height)
            #expect(document.frame.height >= 200 * 60)
            withExtendedLifetime(window) {}
        }

        @Test func selectAllAndCopyProducesExactPlainText() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 500, horizontalPadding: 16),
                laysOutItems: true,
                scrollBehavior: .default)
            let controller = DisplayController(configuration: config)
            let items: [any DisplayItem] = [
                TestTextItem(id: "a", text: "Hello AquaDisplay"),
                TestTextItem(id: "b", text: "Second line"),
            ]
            controller.setItems(items)
            let (window, _, document) = makeHostedView(controller: controller)
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            withExtendedLifetime(window) {
                #expect(!controller.isAwaitingInitialAlignment)
                document.selectAll(nil)
                #expect(controller.selectedText() == "Hello AquaDisplay\nSecond line")
                #expect(document.selectionAnchorRect != .null)
            }
        }

        @Test func overlayProviderMountsReusesAndPoolsViewsAcrossScroll() async throws {
            let config = DisplayConfiguration(
                layout: ListLayout(maxWidth: 400, horizontalPadding: 16),
                laysOutItems: true,
                scrollBehavior: .default)
            let controller = DisplayController(configuration: config)
            let items: [any DisplayItem] = (0..<40).map {
                OverlayTestItem(id: "o\($0)", label: "Badge \($0)", height: 60)
            }
            controller.setItems(items)
            let provider = RecordingOverlayProvider()
            let (window, scrollView, document) = makeHostedView(
                controller: controller, size: NSSize(width: 500, height: 300))
            for _ in 0..<80 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            withExtendedLifetime(window) {
                // Mount items once while overlayProvider is still nil, then attach provider late.
                document.needsLayout = true
                document.layoutSubtreeIfNeeded()
                document.overlayProvider = provider
                document.layoutSubtreeIfNeeded()
                let initialCreated = provider.createdCount
                #expect(initialCreated > 0)
                #expect(provider.configured["o0"] == "Badge 0")

                let bottom = max(0, document.frame.height - scrollView.contentSize.height)
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: bottom))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                document.needsLayout = true
                document.layoutSubtreeIfNeeded()

                #expect(provider.reusedCount > 0)
                #expect(provider.configured["o39"] == "Badge 39")
                #expect(provider.createdCount < items.count)
            }
        }

        @Test func overlayHostHandlesLateProviderSwapAndExactSlotReuse() {
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
            let host = DisplayOverlayHost(container: container)

            final class TaggedProvider: DisplayOverlayProvider {
                let tag: String
                var created: [NSView] = []
                var recycled: [NSView] = []
                var configured: [(ObjectIdentifier, String)] = []
                init(tag: String) { self.tag = tag }
                func makeOverlayView(reuseIdentifier: String) -> DisplayPlatformView {
                    let view = NSView()
                    created.append(view)
                    return view
                }
                func configureOverlayView(
                    _ view: DisplayPlatformView, for slot: DisplayOverlaySlot
                ) {
                    configured.append((ObjectIdentifier(view), slot.id))
                }
                func prepareOverlayViewForReuse(
                    _ view: DisplayPlatformView, reuseIdentifier: String
                ) {
                    recycled.append(view)
                }
            }

            host.isVoiceOverOn = { false }

            // 1. Late provider assignment mounts overlays cleanly.
            let slotA = DisplayOverlaySlot(
                id: "a", reuseIdentifier: "btn", frame: CGRect(x: 0, y: 0, width: 20, height: 20),
                payload: "a")
            let slotB = DisplayOverlaySlot(
                id: "b", reuseIdentifier: "btn", frame: CGRect(x: 30, y: 0, width: 20, height: 20),
                payload: "b")
            let providerA = TaggedProvider(tag: "A")
            #expect(host.setProvider(providerA))
            host.show(itemID: "item0", slots: [slotA], origin: .zero)
            let viewA = providerA.created[0]
            #expect(container.subviews.count == 1)

            // 2. Inserting slotB before slotA preserves slotA's exact view identity instead of stealing it.
            host.show(itemID: "item0", slots: [slotB, slotA], origin: .zero)
            #expect(providerA.created.count == 2)
            #expect(providerA.configured.suffix(2).last?.0 == ObjectIdentifier(viewA))
            #expect(providerA.configured.suffix(2).last?.1 == "a")

            // 3. Replacing slotB with slotC recycles slotB via prepareOverlayViewForReuse before reuse.
            let slotC = DisplayOverlaySlot(
                id: "c", reuseIdentifier: "btn", frame: CGRect(x: 60, y: 0, width: 20, height: 20),
                payload: "c")
            host.show(itemID: "item0", slots: [slotC, slotA], origin: .zero)
            #expect(providerA.recycled.count == 1)
            #expect(providerA.created.count == 2)

            // 4. Clearing provider removes all views (including pooled views) from container.
            #expect(!host.setProvider(nil))
            #expect(container.subviews.isEmpty)

            // 5. Swapping to providerB never hands providerA's views to providerB.
            let providerB = TaggedProvider(tag: "B")
            #expect(host.setProvider(providerB))
            host.show(itemID: "item0", slots: [slotA], origin: .zero)
            #expect(providerB.created.count == 1)
            #expect(container.subviews.count == 1)
        }

        /// VoiceOver stays on a view that is hidden, and would be on another message's button once that uses the view.
        @Test func underVoiceOverNoItemGetsAViewThatAnotherHad() {
            final class Provider: DisplayOverlayProvider {
                var shown: [NSView: Set<String>] = [:]
                func makeOverlayView(reuseIdentifier: String) -> NSView { NSView() }
                func configureOverlayView(_ view: NSView, for slot: DisplayOverlaySlot) {
                    shown[view, default: []].insert(slot.id)
                }
            }
            for isVoiceOverOn in [false, true] {
                let container = NSView()
                let host = DisplayOverlayHost(container: container)
                host.isVoiceOverOn = { isVoiceOverOn }
                let provider = Provider()
                _ = host.setProvider(provider)
                for index in 0..<10 {
                    let slot = DisplayOverlaySlot(id: "\(index)", reuseIdentifier: "button", frame: .zero, payload: "")
                    host.show(itemID: "\(index)", slots: [slot], origin: .zero)
                    host.remove(itemID: "\(index)")
                }
                #expect(provider.shown.count == (isVoiceOverOn ? 10 : 1))
                #expect(container.subviews.count == (isVoiceOverOn ? 0 : 1))
            }
        }

        @Test func windowOcclusionReleasesOffscreenBandsWhileKeepingVisibleBands() async throws {
            let controller = DisplayController(
                configuration: DisplayConfiguration(
                    scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
            let items: [any DisplayItem] = (0..<40).map {
                TextItem(id: "r\($0)", text: "Row \($0): " + String(repeating: "word ", count: 15))
            }
            controller.setItems(items)
            let size = NSSize(width: 400, height: 200)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
            let document = DisplayDocumentView(controller: controller)
            document.overlayHost.isVoiceOverOn = { false }
            scrollView.documentView = document
            window.contentView = scrollView
            window.layoutIfNeeded()
            for _ in 0..<100 where controller.isAwaitingInitialAlignment {
                try await Task.sleep(for: .milliseconds(10))
            }
            try withExtendedLifetime(window) {
                document.needsLayout = true
                document.layoutSubtreeIfNeeded()
                let itemsLayer = document.subviews.first?.layer
                let visibleCount = (itemsLayer?.sublayers ?? []).count {
                    $0.frame.intersects(scrollView.contentView.documentVisibleRect)
                }
                let mountedBefore = itemsLayer?.sublayers?.count ?? 0
                #expect(visibleCount > 0)
                #expect(mountedBefore > visibleCount)

                // A window that is not ordered on screen reports an occluded state (`.visible` absent).
                controller.setNeedsFrameUpdates(true)
                #expect(!document.isDisplayLinkPaused)
                #expect(!window.occlusionState.contains(.visible))
                NotificationCenter.default.post(
                    name: NSWindow.didChangeOcclusionStateNotification, object: window)
                #expect(document.isWindowOccluded)
                #expect(document.isDisplayLinkPaused)
                let mountedAfter = itemsLayer?.sublayers?.count ?? 0
                #expect(mountedAfter == visibleCount)

                // Placement requests while occluded do not re-allocate offscreen bands.
                document.setNeedsItemPlacement()
                #expect((itemsLayer?.sublayers?.count ?? 0) == visibleCount)
                controller.setNeedsFrameUpdates(false)

                // Memory pressure releases offscreen bands and far prepared entries while keeping visible bands.
                document.releaseOffscreenMemory()
                #expect((itemsLayer?.sublayers?.count ?? 0) == visibleCount)

                // Selection rect helpers match full-scan `currentSelectionRects()`.
                controller.selectAll()
                let allRects = controller.currentSelectionRects()
                let firstRect = try #require(allRects.first)
                #expect(document.selectionAnchorRect == firstRect)
                #expect(controller.hasSelectionRect(near: CGPoint(x: firstRect.midX, y: firstRect.midY)))
                #expect(!controller.hasSelectionRect(near: CGPoint(x: -50, y: -50)))
            }
        }

        @Test func resignAndBecomeFirstResponderUpdateSelectionColor() {
            final class KeyWindow: NSWindow {
                override var canBecomeKey: Bool { true }
                override var isKeyWindow: Bool { true }
            }
            let controller = DisplayController(
                configuration: DisplayConfiguration(laysOutItems: false))
            let window = KeyWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let document = DisplayDocumentView(controller: controller)
            document.overlayHost.isVoiceOverOn = { false }
            scrollView.documentView = document
            let other = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            container.addSubview(scrollView)
            container.addSubview(other)
            window.contentView = container
            withExtendedLifetime(window) {
                #expect(window.makeFirstResponder(document))
                #expect(document.mounter.selectionColor == controller.appearance.selectionColor)
                #expect(window.makeFirstResponder(other))
                #expect(
                    document.mounter.selectionColor == controller.appearance.inactiveSelectionColor)
                #expect(window.makeFirstResponder(document))
                #expect(document.mounter.selectionColor == controller.appearance.selectionColor)

                // Programmatic `setAppearance` updates `mounter.selectionColor` during placement.
                let customColor = CGColor(srgbRed: 0.9, green: 0.2, blue: 0.3, alpha: 1)
                controller.setAppearance(
                    DisplayAppearance(
                        isDark: false, selectionColor: customColor,
                        inactiveSelectionColor: controller.appearance.inactiveSelectionColor,
                        colors: controller.appearance.colors))
                #expect(document.mounter.selectionColor == customColor)
            }
        }
    }

    @MainActor
    struct MacScrollableRegionRoutingTests {
        private final class RecordingScrollView: NSScrollView {
            var received = 0
            override func scrollWheel(with event: NSEvent) { received += 1 }
        }

        private func scrollEvent(
            dx: Int32, dy: Int32, phase: CGScrollPhase?,
            momentum: CGMomentumScrollPhase = .none
        ) -> NSEvent? {
            guard
                let cg = CGEvent(
                    scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy,
                    wheel2: dx, wheel3: 0)
            else { return nil }
            if let phase {
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            }
            cg.setIntegerValueField(
                .scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
            return NSEvent(cgEvent: cg)
        }

        private func make() -> (DisplayScrollableRegionView, RecordingScrollView) {
            let outer = RecordingScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
            let region = DisplayScrollableRegionView(
                frame: NSRect(x: 0, y: 0, width: 300, height: 100))
            region.outerScrollView = outer
            return (region, outer)
        }

        @Test func verticalSwipeDriftingSidewaysScrollsOuterViewOnly() throws {
            let (region, outer) = make()
            region.scrollWheel(with: try #require(scrollEvent(dx: 0, dy: -12, phase: .began)))
            region.scrollWheel(with: try #require(scrollEvent(dx: 9, dy: -2, phase: .changed)))
            region.scrollWheel(with: try #require(scrollEvent(dx: 0, dy: 0, phase: .ended)))
            region.scrollWheel(
                with: try #require(scrollEvent(dx: 6, dy: -1, phase: nil, momentum: .begin)))
            #expect(outer.received == 4)
        }

        @Test func horizontalSwipeStaysInRegionEvenWhenDriftingVertical() throws {
            let (region, outer) = make()
            region.scrollWheel(with: try #require(scrollEvent(dx: -12, dy: 1, phase: .began)))
            region.scrollWheel(with: try #require(scrollEvent(dx: -1, dy: -20, phase: .changed)))
            region.scrollWheel(
                with: try #require(scrollEvent(dx: 0, dy: -8, phase: nil, momentum: .continuous)))
            #expect(outer.received == 0)
            region.scrollWheel(with: try #require(scrollEvent(dx: 0, dy: -5, phase: .began)))
            #expect(outer.received == 1)
        }

        @Test func discreteMouseWheelRoutesToOuterView() throws {
            let (region, outer) = make()
            region.scrollWheel(with: try #require(scrollEvent(dx: 0, dy: -3, phase: nil)))
            #expect(outer.received == 1)
        }
    }
#endif
