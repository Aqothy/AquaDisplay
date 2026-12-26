import AquaText
import Foundation

// A selection's ends are item positions (an item ID and a UTF-16 offset into its text). Item
// mutations move them the way a text view or browser moves a selection through an edit, so they
// stay on their characters however the text is split into items and whatever IDs those carry. An
// end in an item that keeps its content stays put. Otherwise it is placed in the text of the run of
// changed items around it, joined as for copying: it keeps its place when the text before it
// survives; it shifts with the edit when the text from just before it to the run's end survives at
// the end, or exactly once after the first change; else it moves to where the changed text begins,
// as DOM range boundaries do (https://dom.spec.whatwg.org/#concept-cd-replace). The texts are
// compared from either end only as far as they agree, so an edit costs what it leaves unchanged
// around the ends.
//
// UIKit's input delegate must hear textWillChange before the document changes and textDidChange
// after, and each pair dismisses the edit menu, so the controller predicts from the items about to
// go in whether the selected text changes and notifies exactly then.
extension DisplayController {
    struct SelectionEdit {
        var landing: DisplaySelection?
        var lands = false
        var dragAnchor: DisplaySelection?
        var landsDragAnchor = false
        var changesText = false
        var redraws = false
    }

    struct PendingSplice {
        let range: Range<Int>
        let items: [any DisplayItem]
        var prepared: [String: any DisplayPreparedItem] = [:]

        func touches(_ window: ClosedRange<Int>) -> Bool {
            range.upperBound > window.lowerBound && range.lowerBound <= window.upperBound
        }
    }

    typealias SelectionBound = (index: Int, offset: Int)
    private typealias Ends = (start: SelectionBound, end: SelectionBound, isForward: Bool)

    /// Notifies the host before a mutation that changes the selected text, and works out where the
    /// selection and any drag anchor land. `pending` describes the mutation within `window`, the
    /// only items whose change can matter, or returns `nil` when it touches none of them. Pair with
    /// ``finishSelectionEdit()`` after the mutation.
    func beginSelectionEdit(_ pending: (_ window: ClosedRange<Int>) -> PendingSplice?) {
        guard selection != nil || dragAnchor != nil else { return }
        let ends = selection.flatMap { orderedEnds(of: $0) }
        let dragEnds = dragAnchor.flatMap { orderedEnds(of: $0) }
        let lower = min(ends?.start.index ?? .max, dragEnds?.start.index ?? .max)
        let upper = max(ends?.end.index ?? .min, dragEnds?.end.index ?? .min)
        guard lower <= upper, let splice = pending(lower...upper) else { return }
        let texts = SpliceTexts(self, splice)
        var edit = pendingSelectionEdit ?? SelectionEdit()
        var touched = false
        if let dragEnds, splice.touches(dragEnds.start.index...dragEnds.end.index) {
            edit.dragAnchor = landedDragAnchor(dragEnds, texts)
            edit.landsDragAnchor = true
            touched = true
        }
        if let current = selection, let ends, splice.touches(ends.start.index...ends.end.index) {
            let landed: (start: SelectionBound, end: SelectionBound)?
            let changesText: Bool
            if ends.start == ends.end {
                landed = land(ends.start, isEnd: false, texts).map { ($0, $0) }
                changesText = false
            } else if let start = land(ends.start, isEnd: false, texts),
                let end = land(ends.end, isEnd: true, texts), start < end
            {
                landed = (start, end)
                changesText = selectedTextChanges(from: ends, to: (start, end), texts)
            } else {
                landed = nil
                changesText = hasSelectedText(from: ends.start, to: ends.end)
            }
            let landing = landed.map {
                landedSelection(from: $0.start, to: $0.end, isForward: ends.isForward, texts)
            }
            if changesText, !edit.changesText {
                host?.selectedTextWillChange()
                edit.changesText = true
            }
            if landing != current {
                edit.landing = landing
                edit.lands = true
            }
            touched = touched || changesText || landing != current
        }
        if touched { pendingSelectionEdit = edit }
    }

    /// Keeps the selection in its text through a theme change, which can change the text of any item. The host
    /// always hears of it: comparing all the selected text would mean making it twice.
    func editSelection(changingTheme change: () -> Void) {
        var edit = pendingSelectionEdit ?? SelectionEdit()
        let hadText = hasNonEmptySelection
        if hadText, !edit.changesText {
            host?.selectedTextWillChange()
            edit.changesText = true
        }
        change()
        edit.landing = selection.map(clamped)
        if hadText, edit.landing?.isEmpty == true { edit.landing = nil }
        edit.lands = edit.landing != selection
        edit.dragAnchor = dragAnchor.map(clamped)
        edit.landsDragAnchor = true
        pendingSelectionEdit = edit
        finishSelectionEdit()
    }

    /// Moves the selection and drag anchor to where the mutation landed them, so later mutations in
    /// a batch see them there. The host hears the outcome when the outermost ``updating(_:)`` batch
    /// ends.
    func finishSelectionEdit() {
        guard var edit = pendingSelectionEdit else { return }
        if edit.lands {
            edit.lands = false
            let had = selection != nil
            selection = edit.landing
            if had != (selection != nil) { syncBackfillPause() }
            edit.redraws = true
        }
        if edit.landsDragAnchor {
            let anchor = edit.dragAnchor
            edit.dragAnchor = nil
            edit.landsDragAnchor = false
            if dragAnchor != nil { dragAnchor = anchor }
        }
        guard updateDepth == 0 else {
            pendingSelectionEdit = edit
            return
        }
        pendingSelectionEdit = nil
        if edit.changesText { host?.selectedTextDidChange() }
        if edit.redraws { host?.setNeedsSelectionDisplay() }
    }

    /// Where a drag anchor lands: its ends move as a selection's do, and when the text on one
    /// side is gone the anchor collapses onto the other, as a DOM range's boundaries collapse to
    /// where a removed node was, so the drag goes on from there. `nil` only when no text is left.
    private func landedDragAnchor(_ ends: Ends, _ texts: SpliceTexts) -> DisplaySelection? {
        let landedStart = land(ends.start, isEnd: false, texts)
        let landedEnd = land(ends.end, isEnd: true, texts)
        guard let start = landedStart ?? landedEnd, let end = landedEnd ?? landedStart else { return nil }
        return landedSelection(from: start, to: end < start ? start : end, isForward: ends.isForward, texts)
    }

    private func orderedEnds(of selection: DisplaySelection) -> Ends? {
        guard let a = itemIndex.index(for: selection.anchor.itemID),
            let f = itemIndex.index(for: selection.focus.itemID)
        else { return nil }
        let anchor = (index: a, offset: selection.anchor.offset)
        let focus = (index: f, offset: selection.focus.offset)
        return anchor <= focus ? (anchor, focus, true) : (focus, anchor, false)
    }

    private func landedSelection(
        from start: SelectionBound, to end: SelectionBound, isForward: Bool, _ texts: SpliceTexts
    ) -> DisplaySelection {
        let first = TextPosition(itemID: pendingItem(at: start.index, texts.splice).id, offset: start.offset)
        let last = TextPosition(itemID: pendingItem(at: end.index, texts.splice).id, offset: end.offset)
        return isForward ? DisplaySelection(anchor: first, focus: last) : DisplaySelection(anchor: last, focus: first)
    }

    // MARK: Landing

    fileprivate typealias Hunk = (old: Range<Int>, new: Range<Int>)

    private func land(_ bound: SelectionBound, isEnd: Bool, _ texts: SpliceTexts) -> SelectionBound? {
        let splice = texts.splice
        let range = splice.range
        if bound.index < range.lowerBound { return bound }
        if bound.index >= range.upperBound { return (bound.index + splice.items.count - range.count, bound.offset) }
        if let kept = texts.keptIndex(ofOld: bound.index) { return (kept, bound.offset) }
        let hunk = texts.hunk(around: bound.index)
        switch streamBound(bound, isEnd: isEnd, hunk, texts) {
        // No text on the bound's side within the change: it stays beside the text outside it.
        case .start where isEnd, .end where !isEnd:
            break
        case let place:
            if let landed = textLanding(of: place, isEnd: isEnd, hunk, texts) { return landed }
        }
        // Nothing selectable on the bound's side: it goes to the text beside the changed items.
        if isEnd {
            for i in stride(from: hunk.new.lowerBound - 1, through: 0, by: -1) where texts.isSelectable(new: i) {
                return pendingLength(at: i, splice).map { (i, $0) }
            }
            return nil
        }
        let count = items.count - range.count + splice.items.count
        for i in hunk.new.upperBound..<count where texts.isSelectable(new: i) {
            return (i, 0)
        }
        return nil
    }

    private enum StreamBound {
        case start, end
        case at(index: Int, byte: Int)
    }

    private func streamBound(_ bound: SelectionBound, isEnd: Bool, _ hunk: Hunk, _ texts: SpliceTexts) -> StreamBound {
        if let source = texts.old(bound.index) {
            return .at(index: bound.index, byte: source.utf8Offset(of: bound.offset))
        }
        // An end in an item without text sits after the text before it; a start, before the text
        // after it.
        if isEnd {
            for i in stride(from: bound.index - 1, through: hunk.old.lowerBound, by: -1) {
                if let source = texts.old(i) { return .at(index: i, byte: source.text.utf8.count) }
            }
            return .start
        }
        for i in (bound.index + 1)..<hunk.old.upperBound where texts.old(i) != nil {
            return .at(index: i, byte: 0)
        }
        return .end
    }

    private func textLanding(
        of bound: StreamBound, isEnd: Bool, _ hunk: Hunk, _ texts: SpliceTexts
    ) -> SelectionBound? {
        let none = hunk.old.lowerBound..<hunk.old.lowerBound
        var (before, after, cut) = (hunk.old, hunk.old, (index: Int, byte: Int)?.none)
        switch bound {
        case .start: before = none
        case .end: after = none
        case .at(let index, let byte): cut = (index, byte)
        }

        // The text before the bound survives: the bound keeps its place. If a mark or emoji after it now
        // joins the character before it, the selection takes in all of that character.
        var oldFront = ChunkReader(texts, isOld: true, before, backward: false, cut: cut)
        var newFront = ChunkReader(texts, isOld: false, hunk.new, backward: false, cut: nil)
        let front = match(&oldFront, &newFront)
        guard let frontStop = front.stop else { return nil }
        if front.matchesAll { return selectionBound(at: rounded(frontStop, up: isEnd, texts), texts) }
        let editStart = rounded(frontStop, texts)

        // The text from just before the bound to the end survives: the bound shifts with the edit.
        var oldBack = ChunkReader(texts, isOld: true, after, backward: true, cut: cut)
        var newBack = ChunkReader(texts, isOld: false, hunk.new, backward: true, cut: nil)
        let back = match(&oldBack, &newBack)
        if back.matchesAll, let landing = back.stop, landing >= editStart,
            rounded(landing, texts) == landing,
            let character = characterBefore(bound, hunk, texts),
            character == characterBefore(.at(index: landing.index, byte: landing.byte), isOld: false, hunk, texts)
        {
            return selectionBound(at: landing, texts)
        }
        if let landing = tailLanding(of: bound, from: editStart, hunk, texts) { return landing }
        // The bound was in the changed text: it goes to where that begins.
        return selectionBound(at: editStart, texts)
    }

    /// Where a bound lands when the text from just before it to the end of the changed text
    /// appears exactly once after the first change, as when a change before the bound comes with
    /// text streaming in after it. A text that fits more than one place moves nothing.
    private func tailLanding(
        of bound: StreamBound, from editStart: (index: Int, byte: Int), _ hunk: Hunk, _ texts: SpliceTexts
    ) -> SelectionBound? {
        guard let character = characterBefore(bound, hunk, texts) else { return nil }
        var needle = String(character)
        if case .at(let index, let byte) = bound {
            for i in index..<hunk.old.upperBound {
                guard let text = texts.text(at: i, true) else { continue }
                if i == index {
                    needle += text[text.utf8.index(text.startIndex, offsetBy: byte)...]
                } else {
                    needle += "\n"
                    needle += text
                }
            }
        }
        var haystack = ""
        var starts: [(index: Int, start: Int)] = []
        for i in hunk.new {
            guard let text = texts.text(at: i, false) else { continue }
            if !starts.isEmpty { haystack += "\n" }
            starts.append((i, haystack.utf8.count))
            haystack += text
        }
        guard let from = starts.first(where: { $0.index == editStart.index }).map({ $0.start + editStart.byte })
        else { return nil }
        let found = haystack.withUTF8 { h in
            needle.withUTF8 { n -> Int? in
                guard let base = h.baseAddress, let key = n.baseAddress else { return nil }
                func find(from offset: Int) -> Int? {
                    guard offset < h.count,
                        let hit = memmem(base + offset, h.count - offset, key, n.count)
                    else { return nil }
                    return UnsafeRawPointer(hit) - UnsafeRawPointer(base)
                }
                guard let first = find(from: from), find(from: first + 1) == nil else { return nil }
                return first
            }
        }
        guard let first = found else { return nil }
        let landing = first + String(character).utf8.count
        guard let piece = starts.last(where: { $0.start <= landing }) else { return nil }
        let candidate = (piece.index, landing - piece.start)
        guard rounded(candidate, texts) == candidate else { return nil }
        return selectionBound(at: candidate, texts)
    }

    private func selectionBound(at position: (index: Int, byte: Int), _ texts: SpliceTexts) -> SelectionBound? {
        texts.new(position.index).map { (position.index, $0.utf16Offset(ofUTF8: position.byte)) }
    }

    /// `position`, or the start of the character it is inside, or with `up` the end.
    private func rounded(
        _ position: (index: Int, byte: Int), up: Bool = false, _ texts: SpliceTexts
    ) -> (index: Int, byte: Int) {
        guard let text = texts.new(position.index)?.text, position.byte > 0, position.byte < text.utf8.count
        else { return position }
        let (utf8, utf16) = (text.utf8, text.utf16)
        let index = utf8.index(utf8.startIndex, offsetBy: position.byte)
        // Of all pairs of ASCII characters, only CRLF is one character.
        if utf8[index] < 0x80, utf8[index] != 0x0A, utf8[utf8.index(before: index)] < 0x80 { return position }
        let offset = utf16.distance(from: utf16.startIndex, to: index)
        let character = TextLayoutEngine.clusterRange(in: text as NSString, at: offset)
        let edge = up && offset > character.location ? NSMaxRange(character) : character.location
        return (position.index, utf8.distance(from: utf8.startIndex, to: utf16.index(utf16.startIndex, offsetBy: edge)))
    }

    /// The character just before a place in the changed text: in its item's text, or the separator
    /// after an earlier item.
    private func characterBefore(
        _ bound: StreamBound, isOld: Bool = true, _ hunk: Hunk, _ texts: SpliceTexts
    ) -> Unicode.Scalar? {
        let range = isOld ? hunk.old : hunk.new
        let index: Int
        let byte: Int
        switch bound {
        case .start:
            return nil
        case .end:
            guard let last = range.reversed().first(where: { texts.text(at: $0, isOld) != nil }),
                let text = texts.text(at: last, isOld)
            else { return nil }
            (index, byte) = (last, text.utf8.count)
        case .at(let i, let b):
            (index, byte) = (i, b)
        }
        if byte > 0, let text = texts.text(at: index, isOld) {
            let scalars = text.unicodeScalars
            return scalars[scalars.index(before: text.utf8.index(text.startIndex, offsetBy: byte))]
        }
        for i in stride(from: index - 1, through: range.lowerBound, by: -1) where texts.text(at: i, isOld) != nil {
            return "\n"
        }
        return nil
    }

    // MARK: Comparing touched text

    fileprivate struct Chunk {
        // `nil` for a synthetic inter-item newline separator.
        let index: Int?
        let text: Substring
    }

    /// Reads `a` and `b` in step until `a` runs out or they differ. Returns whether all of `a`
    /// matched, and where `b` stopped, as a UTF-8 offset into one of its items' text (`nil` when
    /// `b` has no text).
    private func match(
        _ a: inout ChunkReader, _ b: inout ChunkReader
    ) -> (matchesAll: Bool, stop: (index: Int, byte: Int)?) {
        let backward = a.backward
        var x = a.read()
        var y = b.read()
        var (xUsed, yUsed) = (0, 0)
        var lastPiece: Chunk?
        var matchesAll = false
        while true {
            guard let cx = x else {
                matchesAll = true
                break
            }
            let xLeft = cx.text.utf8.count - xUsed
            if xLeft == 0 {
                (x, xUsed) = (a.read(), 0)
                continue
            }
            guard let cy = y else { break }
            let yLeft = cy.text.utf8.count - yUsed
            if yLeft == 0 {
                if cy.index != nil { lastPiece = cy }
                (y, yUsed) = (b.read(), 0)
                continue
            }
            let n = min(xLeft, yLeft)
            let same = Self.commonRun(cx.text, xUsed, cy.text, yUsed, n, backward: backward)
            xUsed += same
            yUsed += same
            if same < n { break }
        }
        func edge(of piece: Chunk?, atEnd: Bool) -> (index: Int, byte: Int)? {
            guard let piece, let index = piece.index else { return nil }
            return (index, atEnd ? piece.text.utf8.count : 0)
        }
        guard let cy = y else { return (matchesAll, edge(of: lastPiece, atEnd: !backward)) }
        if let index = cy.index { return (matchesAll, (index, backward ? cy.text.utf8.count - yUsed : yUsed)) }
        // In a separator: on its near side is the edge of the piece read before it, on its far
        // side the edge of the next.
        if yUsed == 0 { return (matchesAll, edge(of: lastPiece, atEnd: !backward)) }
        return (matchesAll, edge(of: b.read(), atEnd: backward))
    }

    /// How many of the `n` bytes after `aUsed` and `bUsed` (before them, counting from the ends,
    /// when `backward`) agree, from the reading end.
    fileprivate static func commonRun(
        _ a: Substring, _ aUsed: Int, _ b: Substring, _ bUsed: Int, _ n: Int, backward: Bool
    ) -> Int {
        let aStart = backward ? a.utf8.count - aUsed - n : aUsed
        let bStart = backward ? b.utf8.count - bUsed - n : bUsed
        func run(_ x: UnsafeBufferPointer<UInt8>, _ y: UnsafeBufferPointer<UInt8>) -> Int {
            guard let p = x.baseAddress, let q = y.baseAddress else { return 0 }
            if memcmp(p, q, n) == 0 { return n }
            var k = 0
            if backward {
                while k < n, x[n - 1 - k] == y[n - 1 - k] { k += 1 }
            } else {
                while k < n, x[k] == y[k] { k += 1 }
            }
            return k
        }
        let result = a.utf8.withContiguousStorageIfAvailable { x in
            b.utf8.withContiguousStorageIfAvailable { y in
                run(
                    UnsafeBufferPointer(rebasing: x[aStart..<(aStart + n)]),
                    UnsafeBufferPointer(rebasing: y[bStart..<(bStart + n)]))
            }
        }
        if case let result?? = result { return result }
        // Bridged text without contiguous UTF-8.
        let x = Array(a.utf8.dropFirst(aStart).prefix(n))
        let y = Array(b.utf8.dropFirst(bStart).prefix(n))
        return x.withUnsafeBufferPointer { x in y.withUnsafeBufferPointer { y in run(x, y) } }
    }

    // MARK: Selected text

    /// Whether the text from `old.start` to `old.end` as ``text(from:to:)`` builds it differs from
    /// the text between the landed bounds. Items outside the splice keep their text, so the
    /// selection before and after splits into the same leading and trailing parts around the
    /// touched ones, and only those are compared.
    private func selectedTextChanges(
        from old: Ends, to new: (start: SelectionBound, end: SelectionBound), _ texts: SpliceTexts
    ) -> Bool {
        let (start, end) = (old.start, old.end)
        let range = texts.splice.range
        let newRange = range.lowerBound..<(range.lowerBound + texts.splice.items.count)
        let oldParts = parts(max(start.index, range.lowerBound), min(end.index, range.upperBound - 1), start, end) {
            texts.old($0)
        }
        let newParts = parts(
            max(new.start.index, newRange.lowerBound), min(new.end.index, newRange.upperBound - 1), new.start, new.end
        ) { texts.new($0) }
        if oldParts.isEmpty != newParts.isEmpty {
            // Touched parts appear or vanish: that adds or drops a separator, unless they are all
            // there is and their text is empty.
            let touched = oldParts.isEmpty ? newParts : oldParts
            let before = start.index..<max(start.index, min(end.index + 1, range.lowerBound))
            let after = min(end.index + 1, max(start.index, range.upperBound))..<(end.index + 1)
            return before.contains { isSelectable(at: $0) }
                || after.contains { isSelectable(at: $0) }
                || touched.count > 1 || !touched[0].isEmpty
        }
        // Joined lengths differ whenever the text grows or shrinks, as when streaming, so most
        // changes are settled without reading the text.
        let oldLength = oldParts.reduce(oldParts.count - 1) { $0 + $1.utf8.count }
        let newLength = newParts.reduce(newParts.count - 1) { $0 + $1.utf8.count }
        guard oldLength == newLength else { return true }
        if oldParts.count == 1, newParts.count == 1 { return !Self.sameCodeUnits(oldParts[0], newParts[0]) }
        return !Self.sameCodeUnits(
            Substring(oldParts.joined(separator: "\n")), Substring(newParts.joined(separator: "\n")))
    }

    // Valid Unicode has one UTF-8 and one UTF-16 encoding, so equal UTF-8 means equal UTF-16
    // offsets for the platform.
    private static func sameCodeUnits(_ a: Substring, _ b: Substring) -> Bool {
        a.utf8.count == b.utf8.count && commonRun(a, 0, b, 0, a.utf8.count, backward: false) == a.utf8.count
    }

    private func hasSelectedText(from start: SelectionBound, to end: SelectionBound) -> Bool {
        var count = 0
        for i in start.index...end.index where isSelectable(at: i) {
            guard
                let part = selectionSource(ofItemAt: i)?.part(
                    from: i == start.index ? start.offset : nil, to: i == end.index ? end.offset : nil)
            else { continue }
            count += 1
            if count > 1 || !part.isEmpty { return true }
        }
        return false
    }

    private func parts(
        _ lower: Int, _ upper: Int, _ start: SelectionBound, _ end: SelectionBound,
        source: (Int) -> SelectionSource?
    ) -> [Substring] {
        guard lower <= upper else { return [] }
        var result: [Substring] = []
        for i in lower...upper {
            if let part = source(i)?.part(
                from: i == start.index ? start.offset : nil, to: i == end.index ? end.offset : nil)
            {
                result.append(part)
            }
        }
        return result
    }

    // MARK: Items after the splice

    private func pendingItem(at index: Int, _ splice: PendingSplice) -> any DisplayItem {
        let range = splice.range
        if index < range.lowerBound { return items[index] }
        if index < range.lowerBound + splice.items.count { return splice.items[index - range.lowerBound] }
        return items[index - splice.items.count + range.count]
    }

    private func pendingLength(at index: Int, _ splice: PendingSplice) -> Int? {
        let range = splice.range
        guard (range.lowerBound..<(range.lowerBound + splice.items.count)).contains(index) else {
            return selectableLength(
                ofItemAt: index < range.lowerBound ? index : index - splice.items.count + range.count)
        }
        let item = splice.items[index - range.lowerBound]
        guard let selectable = item as? any SelectableDisplayItem, selectable.isSelectable else { return nil }
        if let prepared = splice.prepared[item.id] as? any SelectablePreparedItem {
            return prepared.selectableLength
        }
        return selectable.selectableUTF16Length(context: context)
    }

    fileprivate func source(ofItemAt index: Int) -> SelectionSource? {
        isSelectable(at: index) ? selectionSource(ofItemAt: index) : nil
    }

    fileprivate func source(
        of item: any DisplayItem, prepared: [String: any DisplayPreparedItem]
    ) -> SelectionSource? {
        guard let selectable = item as? any SelectableDisplayItem, selectable.isSelectable else { return nil }
        if let placeholder = item as? any ExpandableDisplayItem,
            let rendered = placeholder.renderedSelectableText(context: context)
        {
            return SelectionSource(rendered: rendered, of: item, context: context)
        }
        if let prepared = prepared[item.id] as? any SelectablePreparedItem {
            return SelectionSource(text: prepared.selectableString)
        }
        return selectable.selectableText(context: context).map(SelectionSource.init(text:))
    }
}

@MainActor private final class SpliceTexts {
    unowned let controller: DisplayController
    let splice: DisplayController.PendingSplice
    private var oldSources: [DisplayController.SelectionSource??]
    private var newSources: [DisplayController.SelectionSource??]

    init(_ controller: DisplayController, _ splice: DisplayController.PendingSplice) {
        self.controller = controller
        self.splice = splice
        oldSources = Array(repeating: nil, count: splice.range.count)
        newSources = Array(repeating: nil, count: splice.items.count)
    }

    func old(_ index: Int) -> DisplayController.SelectionSource? {
        let k = index - splice.range.lowerBound
        guard oldSources.indices.contains(k) else { return controller.source(ofItemAt: index) }
        if let source = oldSources[k] { return source }
        let source = controller.source(ofItemAt: index)
        oldSources[k] = .some(source)
        return source
    }

    func new(_ index: Int) -> DisplayController.SelectionSource? {
        let k = index - splice.range.lowerBound
        guard newSources.indices.contains(k) else {
            return controller.source(ofItemAt: k < 0 ? index : index - splice.items.count + splice.range.count)
        }
        if let source = newSources[k] { return source }
        let source = controller.source(of: splice.items[k], prepared: splice.prepared)
        newSources[k] = .some(source)
        return source
    }

    func text(at index: Int, _ isOld: Bool) -> String? { (isOld ? old(index) : new(index))?.text }

    func isSelectable(new index: Int) -> Bool {
        let k = index - splice.range.lowerBound
        guard splice.items.indices.contains(k) else {
            return controller.isSelectable(at: k < 0 ? index : index - splice.items.count + splice.range.count)
        }
        return controller.isSelectable(splice.items[k])
    }

    private lazy var newPositions: [String: Int] = {
        var positions: [String: Int] = [:]
        for (k, item) in splice.items.enumerated() where positions[item.id] == nil { positions[item.id] = k }
        return positions
    }()

    func keptIndex(ofOld index: Int) -> Int? {
        let item = controller.items[index]
        guard let k = newPositions[item.id], splice.items[k].isContentEqual(to: item) else { return nil }
        return splice.range.lowerBound + k
    }

    /// The changed items around old `index`: those between the nearest items on either side that
    /// stay with the same content, so separate edits in one splice move bounds separately.
    func hunk(around index: Int) -> DisplayController.Hunk {
        let range = splice.range
        let newRange = range.lowerBound..<(range.lowerBound + splice.items.count)
        var lower = index - 1
        var keptBefore: Int?
        while lower >= range.lowerBound {
            if let kept = keptIndex(ofOld: lower) {
                keptBefore = kept
                break
            }
            lower -= 1
        }
        var upper = index + 1
        var keptAfter: Int?
        while upper < range.upperBound {
            if let kept = keptIndex(ofOld: upper) {
                keptAfter = kept
                break
            }
            upper += 1
        }
        let newLower = keptBefore.map { $0 + 1 } ?? newRange.lowerBound
        let newUpper = keptAfter ?? newRange.upperBound
        // Kept items out of order: read the splice as one change.
        guard newLower <= newUpper else { return (range, newRange) }
        return ((lower + 1)..<upper, newLower..<newUpper)
    }
}

@MainActor private struct ChunkReader {
    let texts: SpliceTexts
    let isOld: Bool
    let backward: Bool
    private var next: Int
    private let end: Int
    private let cut: (index: Int, byte: Int)?
    private var needsSeparator = false
    private var held: DisplayController.Chunk?

    init(_ texts: SpliceTexts, isOld: Bool, _ range: Range<Int>, backward: Bool, cut: (index: Int, byte: Int)?) {
        self.texts = texts
        self.isOld = isOld
        self.backward = backward
        next = backward ? range.upperBound - 1 : range.lowerBound
        end = backward ? range.lowerBound - 1 : range.upperBound
        self.cut = cut.flatMap { range.contains($0.index) ? $0 : nil }
    }

    mutating func read() -> DisplayController.Chunk? {
        if let chunk = held {
            held = nil
            return chunk
        }
        while next != end {
            let index = next
            next += backward ? -1 : 1
            guard let text = texts.text(at: index, isOld) else { continue }
            var piece = text[...]
            if let cut, cut.index == index {
                let at = text.utf8.index(text.startIndex, offsetBy: cut.byte)
                piece = backward ? text[at...] : text[..<at]
                next = end
            }
            let chunk = DisplayController.Chunk(index: index, text: piece)
            guard needsSeparator else {
                needsSeparator = true
                return chunk
            }
            held = chunk
            return DisplayController.Chunk(index: nil, text: "\n")
        }
        return nil
    }
}
