import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay
@testable import AquaText

/// Checks that what a host shows is right, and depends only on its current state, never on how it got
/// there.
///
/// Random edits, scrolls, resizes, theme changes, selections, and reattachments run against a real
/// platform host. Once it settles, a new host given the same items, sizes, appearance, selection,
/// and scroll position must show the same pixels, highlights, overlays, and code scroll offsets.
/// That one property fails for any state left over from an earlier step: a stale height, bitmap,
/// layer, overlay, cached layout, or scroll anchor. Two hosts can be wrong in the same way, so the
/// settled one must also match its items drawn directly, without a host.
@Suite(.serialized)
@MainActor
struct HostHistoryTests {
    enum Kind: String, CaseIterable, CustomDebugStringConvertible, Sendable {
        case text, long, huge, card, code, grid, overlay, placeholder, mixed, themed, picture, album, inline
        var debugDescription: String { "." + rawValue }
    }

    /// What a view comes back from, at the place it had.
    enum Absence: CaseIterable, Sendable { case removed, folded, otherWindow }

    enum Step: Sendable {
        case splice(at: Int, remove: Int, add: [Kind], reusesIDs: Bool)
        case stream(at: Int, chunks: Int)
        case replaceAll(keepEvery: Int, add: [Kind])
        case scroll(Int)
        case resize(width: CGFloat, height: CGFloat)
        case insets(top: CGFloat, bottom: CGFloat)
        case display(scale: CGFloat, isWide: Bool)
        case theme
        case dark
        case select(from: Int, to: Int)
        case deselect
        case scrollCode(Int)
        case releaseMemory
        case comeBack(from: Absence, reloads: Bool)
        case frames(Int)
        case jump(toItem: Int?)
        case gesture
        case cover
        case voiceOver
        case check
    }

    struct Program: Sendable {
        let seed: UInt64
        var steps: [Step]
        var pinsToEnd: Bool { seed.isMultiple(of: 2) }
        var usesColumns: Bool { seed % 5 == 4 }
        /// Every item is where it is in an interface from left to right, with which it is compared.
        var isRightToLeft: Bool { seed % 3 == 1 }
    }

    /// How far a color may be from the same item drawn in one pass. iOS smooths the corners of a card
    /// layer differently from Core Graphics, by up to 62 at 3x.
    #if os(macOS)
        private static let blendTolerance = 3
    #else
        private static let blendTolerance = 62
    #endif

    private struct Drawing: TextAttachmentDrawing {
        func draw(in rect: CGRect, of context: CGContext, color: CGColor, colors: any TextColorResolving) {
            context.setFillColor(color)
            context.fill(rect.insetBy(dx: 2, dy: 2))
        }
    }

    /// One item's identity; its content follows from it, so runs replay exactly.
    private struct Row {
        let id: Int
        let kind: Kind
        var revision = 0

        private static let words = [
            "stream", "layout", "naïve", "日本語", "band", "مرحبا", "👩🏽‍💻", "viewport", "a", "selection", "(fi)",
        ]

        /// Each revision also changes one word partway, as an edit does.
        private func text(_ count: Int) -> String {
            let edited = revision == 0 ? -1 : (revision * 37 + id) % count
            return (0..<count).map { place in
                let word = Self.words[(id * 7 + place * 5 + (place == edited ? 1 : 0)) % Self.words.count]
                return word + (place % 9 == 8 ? "\n" : " ")
            }.joined()
        }

        @MainActor var item: any DisplayItem {
            let name = "row\(id)"
            switch kind {
            case .text:
                // The marks and the background of what it starts with reach out of the item.
                var styled = StyledText("code\u{302}\u{301}\u{303} กี่ g", font: .system(), style: TextRunStyle(backgroundColor: .tertiary))
                styled.append(" " + text(6 + id % 30 + revision * 3), font: .system())
                return TextItem(id: name, styledText: styled)
            case .long:
                // Taller than one raster band, so an edit redraws only some of its bands.
                return TextItem(id: name, text: text(280 + revision), insets: DisplayEdgeInsets(all: 4))
            case .huge:
                // Taller than one selection layer can be.
                return TextItem(id: name, text: text(1_500 + revision), insets: DisplayEdgeInsets(all: 4))
            case .card:
                return TextItem(
                    id: name, text: text(4 + id % 12 + revision),
                    options: TextLayoutOptions(maximumNumberOfLines: 3), insets: DisplayEdgeInsets(all: 10),
                    backgroundColor: .secondary, cornerRadius: CGFloat(4 + revision % 3))
            case .code:
                let line = "let value\(revision) = compute(\(id)); " + String(repeating: "x", count: 40 + id % 90)
                return WideCodeTestItem(id: name, code: Array(repeating: line, count: 1 + (id + revision) % 6).joined(separator: "\n"))
            case .grid:
                return GridTestItem(
                    id: name, title: "\(name) v\(revision)",
                    rows: (0..<(2 + (id + revision) % 9)).map { row in (0..<(2 + id % 4)).map { text(1 + (row + $0 + revision) % 5) } })
            case .overlay:
                return OverlayTestItem(id: name, label: "\(name) v\(revision)", height: CGFloat(36 + (id + revision) % 3 * 20))
            case .placeholder:
                return LazyPlaceholderItem(
                    id: name, groupID: "group\(id)", sourceText: text(8),
                    expandedParts: (0...(id % 3)).map { "part \($0) v\(revision) " + text(5 + $0 * 9) },
                    estimated: CGFloat(30 + id % 5 * 40))
            case .mixed:
                return TestTextItem(id: name, text: text(3 + revision), isSelectable: !id.isMultiple(of: 4))
            case .themed:
                return ThemedItem(id: name, text: text(5 + revision))
            case .picture:
                return ImageItem(
                    id: name, source: .key(PictureProvider.key(id + revision)),
                    sizing: .fixed(CGSize(width: 120, height: 40 + id % 5 * 30)), insets: DisplayEdgeInsets(all: 6),
                    placeholderColor: .secondary, failureColor: .primary, backgroundColor: .tertiary)
            case .album:
                // Mostly taller than the view, and an edit can add, drop, or change some of its pictures.
                return ImageLoadingTests.Album(
                    id: name,
                    keys: (0..<((id * 7 + revision) % 30)).map { PictureProvider.key(id + $0 + revision / 2) },
                    rowHeight: CGFloat(30 + id % 4 * 40), failureColor: .primary)
            case .inline:
                var styled = StyledText()
                for place in 0..<(2 + id % 9 + revision) {
                    styled.append(text(1 + (id + place) % 4), font: .system())
                    let contents: [any TextAttachmentContent] = [
                        AttachedImage(source: .key(PictureProvider.key(id + place + revision / 2))),
                        AttachedView(reuseIdentifier: "chip", payload: "\(name) \(place) v\(revision)"), Drawing(),
                    ]
                    let size = CGSize(width: 12 + (id + place) % 5 * 20, height: 10 + (id * place) % 4 * 15)
                    styled.append(
                        TextAttachment(size: size, centeredIn: .system(), text: "thing", content: contents[(id + place) % 3]),
                        font: .system(), style: TextRunStyle(backgroundColor: id.isMultiple(of: 3) ? .tertiary : nil))
                }
                return TextItem(
                    id: name, styledText: styled,
                    options: TextLayoutOptions(maximumNumberOfLines: id.isMultiple(of: 4) ? 3 : 0), insets: DisplayEdgeInsets(all: 5))
            }
        }
    }

    // MARK: Programs

    private static func program(seed: UInt64, count: Int) -> Program {
        var rng = TestRNG(seed: 0x4057_0000 ^ seed)
        func kinds(_ range: Range<Int>) -> [Kind] { (0..<rng.int(in: range)).map { _ in rng.pick(Kind.allCases) } }
        // A theme change matters most once the items in view have been prepared under the old one.
        var steps: [Step] = [
            .splice(at: 0, remove: 0, add: [.themed] + kinds(12..<30) + [.themed], reusesIDs: false), .check, .theme, .check,
        ]
        // Any two events can meet in an order nobody thought of. So a third of the steps go through every pair
        // of the kinds below, by where each starts, which takes 50 histories in a row.
        let kindStarts = [0, 14, 30, 34, 48, 56, 59, 61, 62, 66, 72, 75, 79, 82, 86, 93, 95, 100, 105, 107]
        for place in 0..<count {
            let pair = Int(seed) * (count / 5) + place / 5
            let roll =
                switch place % 5 {
                case 0: kindStarts[pair / kindStarts.count % kindStarts.count]
                case 1: kindStarts[pair % kindStarts.count]
                default: rng.int(in: 0..<109)
                }
            let step: Step =
                switch roll {
                case 0..<14: .splice(at: rng.int(in: 0..<101), remove: rng.int(in: 0..<4), add: kinds(0..<4), reusesIDs: rng.chance(30))
                case 14..<30: .stream(at: rng.chance(60) ? 100 : rng.int(in: 0..<101), chunks: rng.int(in: 1..<4))
                case 30..<34: .replaceAll(keepEvery: rng.int(in: 1..<4), add: kinds(0..<6))
                case 34..<48: .scroll(rng.int(in: 0..<101))
                case 48..<56: .resize(width: rng.pick([180, 320, 420, 640, 900]), height: rng.pick([200, 420, 700]))
                case 56..<59: .insets(top: rng.pick([0, 20, 60]), bottom: rng.pick([0, 34, 90]))
                case 59..<61: .theme
                case 61..<62: .display(scale: rng.pick([1, 2, 3]), isWide: rng.chance(50))
                case 62..<66: .dark
                case 66..<72: .select(from: rng.int(in: 0..<101), to: rng.int(in: 0..<101))
                case 72..<75: .deselect
                case 75..<79: .scrollCode(rng.int(in: 0..<101))
                case 79..<82: .releaseMemory
                case 82..<86: .comeBack(from: rng.pick(Absence.allCases), reloads: rng.chance(50))
                case 86..<93: .frames(rng.int(in: 1..<6))
                case 93..<95: .jump(toItem: rng.chance(50) ? rng.int(in: 0..<101) : nil)
                case 100..<105: .gesture
                case 105..<107: .cover
                case 107..<109: .voiceOver
                default: .check
                }
            steps.append(step)
        }
        return Program(seed: seed, steps: steps + [.check])
    }

    // MARK: Running

    private static func makeController(_ program: Program) -> DisplayController {
        let layout: any DisplayLayout =
            program.usesColumns
            ? ColumnsLayout(minimumWidth: 200, rowSpacing: 6, inset: 10)
            : ListLayout(maxWidth: 600, horizontalPadding: 12)
        return DisplayController(
            configuration: DisplayConfiguration(
                layout: layout, scrollBehavior: program.pinsToEnd ? .bottomPinned : .default))
    }

    /// Runs `program` and returns the first way the host differs from a new one, if any.
    private static func failure(in program: Program) async -> String? {
        let controller = makeController(program)
        var size = CGSize(width: 420, height: 420)
        var insets: (top: CGFloat, bottom: CGFloat) = (0, 0)
        let rig = HostRig(controller: controller, size: size, isRightToLeft: program.isRightToLeft)
        defer { rig.detach() }
        var rows: [String: Row] = [:]
        var nextID = 0

        func make(_ kinds: [Kind]) -> [any DisplayItem] {
            kinds.map { kind in
                nextID += 1
                let row = Row(id: nextID, kind: kind)
                rows["row\(nextID)"] = row
                return row.item
            }
        }
        func position(_ percent: Int) -> Int { controller.items.count * percent / 100 }

        for (number, step) in program.steps.enumerated() {
            let items = controller.items
            switch step {
            case .splice(let at, let remove, let add, let reusesIDs):
                let start = position(at)
                let range = start..<min(items.count, start + remove)
                var added = make(add)
                if reusesIDs {
                    for item in items[range] where rows[item.id] != nil {
                        rows[item.id]?.revision += 1
                        if let row = rows[item.id] { added.append(row.item) }
                    }
                }
                controller.replaceItems(range, with: added)
            case .stream(let at, let chunks):
                guard !items.isEmpty else { break }
                let index = min(items.count - 1, position(at))
                for _ in 0..<chunks where rows[items[index].id] != nil {
                    rows[items[index].id]?.revision += 1
                    if let row = rows[items[index].id] { controller.updateItems([(index, row.item)]) }
                    controller.frameDidTick()
                }
            case .replaceAll(let keepEvery, let add):
                let kept = items.enumerated().filter { $0.offset.isMultiple(of: keepEvery) }.map(\.element)
                controller.setItems(kept + make(add))
            case .scroll(let percent):
                rig.scroll(
                    to: (controller.layout.totalHeight * CGFloat(percent) / 100).rounded(),
                    pull: rig.view.isLiveScrolling ? CGFloat(percent % 3 * 40) : 0)
            case .resize(let width, let height):
                size = CGSize(width: width, height: height)
                rig.resize(to: size)
            case .insets(let top, let bottom):
                insets = (top, bottom)
                rig.setInsets(insets)
            case .display(let scale, let isWide):
                rig.setScale(scale)
                rig.setWideGamut(isWide)
            case .theme:
                let version = controller.appearance.themeVersion + 1
                controller.setTheme(version, version: version)
            case .dark:
                let old = controller.appearance
                controller.setAppearance(
                    HostRig.appearance(isDark: !old.isDark, theme: old.theme, themeVersion: old.themeVersion))
            case .select(let from, let to):
                let selectable = items.indices.filter { controller.isSelectable(at: $0) }
                guard !selectable.isEmpty else { break }
                func end(_ percent: Int) -> TextPosition {
                    let index = selectable[min(selectable.count - 1, selectable.count * percent / 100)]
                    let length = controller.selectableLength(ofItemAt: index) ?? 0
                    return TextPosition(itemID: items[index].id, offset: length * (percent % 7) / 6)
                }
                controller.setSelection(DisplaySelection(anchor: end(from), focus: end(to)))
            case .deselect: controller.setSelection(nil)
            case .scrollCode(let percent): rig.scrollCode(to: CGFloat(percent * 6))
            case .releaseMemory: rig.releaseMemory()
            case .comeBack(let absence, let reloads):
                let place = controller.savedPlace()
                // Rows without their real heights aren't drawn yet, so a reader has no place in them to lose.
                let isDrawn =
                    place == nil
                    || controller.layout.indices(overlapping: rig.visibleRect).allSatisfy {
                        controller.measuredItemSizes[items[$0].id] != nil
                    }
                /// Clears the list and fills it again, with a new row at the start, as an app that reloads does.
                func reload() {
                    guard reloads else { return }
                    let (items, sizes) = (controller.items, controller.measuredItemSizes)
                    controller.setItems([])
                    controller.setItems(make([.text]) + items, measuredSizes: sizes)
                }
                switch absence {
                case .removed:
                    rig.detach()
                    reload()
                    rig.attach()
                case .folded:
                    rig.resize(to: CGSize(width: size.width, height: 0))
                    reload()
                    rig.resize(to: size)
                case .otherWindow: rig.moveToNewWindow()
                }
                let top = place.map { controller.offset(for: $0) ?? -.infinity }
                // The new row can be a point off its estimate, which in columns moves only the items below it.
                let slack: CGFloat = program.usesColumns ? 1 : 0.5
                // Items measured shorter than their estimates can bring the end up to the view.
                if isDrawn, top.map({ abs($0 - controller.viewportTop) > slack }) ?? (controller.savedPlace() != nil),
                    !controller.isEndVisible
                {
                    return "step \(number): lost its place while \(absence), at \(controller.viewportTop) not \(top.map { "\($0)" } ?? "the end")"
                }
            case .frames(let count):
                for _ in 0..<count {
                    if controller.desiredFrameUpdates { controller.frameDidTick() }
                    try? await Task.sleep(for: .milliseconds(1))
                }
            case .jump(nil): controller.jumpToEnd()
            case .jump(let percent?):
                guard !items.isEmpty else { break }
                controller.scrollToItem(items[min(items.count - 1, position(percent))].id)
            case .gesture: rig.setLiveScrolling(!rig.view.isLiveScrolling)
            case .cover: rig.setCovered(!rig.isCovered)
            case .voiceOver: rig.isVoiceOverOn.toggle()
            case .check:
                rig.setLiveScrolling(false)
                rig.setCovered(false)
                if let error = await compare(rig, size: size, insets: insets, program) {
                    return "step \(number): \(error)"
                }
            }
            let violations = controller.checkInvariants(checkFullIndex: true)
            if !violations.isEmpty { return "step \(number) (\(step)): \(violations.joined(separator: "; "))" }
        }
        return nil
    }

    /// Compares a settled host with a new one opened at the same place, as an app reopens a chat.
    private static func compare(
        _ rig: HostRig, size: CGSize, insets: (top: CGFloat, bottom: CGFloat), _ program: Program
    ) async -> String? {
        let old = rig.controller
        // A selection holds back measuring the items around the view, so both hosts settle without.
        let selection = old.selection
        old.setSelection(nil)
        if let error = await rig.settle() { return error }
        // Reopening this close to the end follows it, even if a selection had stopped this host.
        if program.pinsToEnd, old.isEndVisible {
            old.jumpToEnd()
            if let error = await rig.settle() { return error }
        }
        guard !old.items.isEmpty else { return nil }

        let fresh = makeController(program)
        fresh.setAppearance(old.appearance)
        let sizes = old.items.indices.map { (old.items[$0].id, old.layout.size(at: $0)) }
        fresh.setItems(old.items, measuredSizes: Dictionary(sizes) { first, _ in first })
        fresh.scrollableRegionOffsets = old.scrollableRegionOffsets
        if let place = old.savedPlace() { fresh.restoreSavedPlace(place) }
        let other = HostRig(controller: fresh, size: size, insets: insets, scale: rig.view.scale)
        defer { other.detach() }
        other.setWideGamut(rig.isWideGamut)
        if let error = await other.settle() { return "new host \(error)" }

        // Settling can expand the placeholder a selection ended in.
        if let selection, old.index(forItemID: selection.anchor.itemID) != nil,
            old.index(forItemID: selection.focus.itemID) != nil
        {
            for controller in [old, fresh] { controller.setSelection(selection) }
        }
        let shown = rig.snapshot()
        return shown.difference(from: other.snapshot()).map { "unlike a new host, \($0)" }
            ?? shown.difference(from: rig.reference(), tolerance: Self.blendTolerance).map { "unlike the items drawn directly, \($0)" }
    }

    /// Drops steps while the program still fails, for a while: each failure to settle takes long.
    private static func shrink(_ program: Program, _ error: String) async -> (Program, String) {
        var (best, bestError) = (program, error)
        var chunk = max(1, best.steps.count / 2)
        let deadline = ContinuousClock.now + .seconds(30)
        while chunk >= 1 {
            var start = 0
            while start < best.steps.count - 1, ContinuousClock.now < deadline {
                var candidate = best
                candidate.steps.removeSubrange(start..<min(best.steps.count - 1, start + chunk))
                if let error = await failure(in: candidate) {
                    (best, bestError) = (candidate, error)
                } else {
                    start += chunk
                }
            }
            chunk /= 2
        }
        return (best, bestError)
    }

    /// `AQUADISPLAY_FUZZ_SEED` runs the seeds it lists, to replay a failure.
    nonisolated private static let seeds: [UInt64] =
        ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SEED"].map { $0.split(separator: ",").compactMap { UInt64($0) } }
        ?? Array(0..<UInt64(10 * fuzzScale))

    @Test(arguments: seeds)
    func settledHostMatchesANewHost(seed: UInt64) async {
        let program = Self.program(seed: seed, count: 40)
        guard let error = await Self.failure(in: program) else { return }
        let (minimal, minimalError) = await Self.shrink(program, error)
        Issue.record(
            """
            seed \(seed) (pinsToEnd \(program.pinsToEnd), columns \(program.usesColumns)): \(error)
            Shrunk to \(minimal.steps.count) steps: \(minimalError)
            \(minimal.steps.map { "\($0)" }.joined(separator: "\n"))
            """)
    }
}

/// Text whose size the theme decides, up to the largest that iOS offers, prepared from its old layout when it can be.
struct ThemedItem: DisplayItem, Equatable {
    let id: String
    let text: String

    private func item(_ context: DisplayContext) -> TextItem {
        TextItem(id: id, text: text, font: .system(size: CGFloat(13 + (context.appearance.theme as? Int ?? 0) % 3 * 20)))
    }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        item(context).estimatedSize(for: constraint, context: context)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        item(context).prepare(for: constraint, context: context, previous: previous)
    }
}
