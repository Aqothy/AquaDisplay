import AquaText
import Foundation

// A selection's ends are item positions (an item ID and a UTF-16 offset into its text). Item
// mutations move them the way a text view or browser moves a selection through an edit, so they
// stay on their characters however the text is split into items and whatever IDs those carry. An
// end in an item that keeps its content stays put. Otherwise it is placed in the text of the run of
// changed items around it, joined as for copying: it keeps its place when the text before it
// survives; it shifts with the edit when the text from just before it to the run's end survives at
// the end, or exactly once after the first change; else it moves to where the changed text begins,
// as DOM range boundaries do (https://dom.spec.whatwg.org/#concept-cd-replace).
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
        let old = JoinedText(hunk.old, texts.old)
        if let position = old.position(of: bound, isEnd: isEnd),
            let landed = landing(of: position, isEnd: isEnd, from: old, to: JoinedText(hunk.new, texts.new))
        {
            return landed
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

    /// Where `position` in the text before an edit is in the text after it.
    private func landing(of position: Int, isEnd: Bool, from old: JoinedText, to new: JoinedText) -> SelectionBound? {
        // The text before it survives: it keeps its place. If a mark or emoji after it now joins the character
        // before it, the selection takes in all of that character.
        let same = TextDiff.firstDifferingUTF16(old.text, new.text)
        if position <= same { return new.bound(at: new.rounded(position, up: isEnd)) }
        let editStart = new.rounded(same)

        // The text from just before it to the end survives at the end, so it shifts with the edit. Or it does so
        // exactly once after the first change, as when text streams in after it at the same time. A text that fits
        // more than one place moves nothing.
        let (before, after) = (old.text as NSString, new.text as NSString)
        let isPair = position > 1 && UTF16.isTrailSurrogate(before.character(at: position - 1))
        let kept = before.substring(from: position - (isPair ? 2 : 1))
        func find(from start: Int, _ options: NSString.CompareOptions) -> Int? {
            let range = NSRange(location: start, length: after.length - start)
            let found = after.range(of: kept, options: options.union(.literal), range: range).location
            return found == NSNotFound ? nil : found
        }
        func shifted(_ found: Int) -> SelectionBound? {
            let landing = found + (isPair ? 2 : 1)
            return landing >= editStart && new.rounded(landing) == landing ? new.bound(at: landing) : nil
        }
        if let landed = find(from: 0, [.anchored, .backwards]).flatMap(shifted) { return landed }
        if let found = find(from: editStart, []), find(from: found + 1, []) == nil, let landed = shifted(found) {
            return landed
        }
        // It was in the changed text: it goes to where that begins.
        return new.bound(at: editStart)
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
        return TextDiff.firstDifferingUTF16(oldParts.joined(separator: "\n"), newParts.joined(separator: "\n")) != .max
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

/// The text of some items, joined as for copying.
@MainActor private struct JoinedText {
    private(set) var text = ""
    private var pieces: [(index: Int, start: Int, source: DisplayController.SelectionSource)] = []

    init(_ range: Range<Int>, _ source: (Int) -> DisplayController.SelectionSource?) {
        var start = 0
        for index in range {
            guard let source = source(index) else { continue }
            if !pieces.isEmpty { text += "\n" }
            pieces.append((index, start, source))
            text += source.text
            start += source.text.utf16.count + 1
        }
    }

    /// In an item without text, an end sits after the text before it, and a start before the text after it.
    func position(of bound: DisplayController.SelectionBound, isEnd: Bool) -> Int? {
        if let piece = pieces.first(where: { $0.index == bound.index }) {
            return piece.start + piece.source.offsetInText(bound.offset)
        }
        if !isEnd { return pieces.first { $0.index > bound.index }?.start }
        return pieces.last { $0.index < bound.index }.map { $0.start + $0.source.text.utf16.count }
    }

    func bound(at position: Int) -> DisplayController.SelectionBound? {
        pieces.last { $0.start <= position }.map { ($0.index, $0.source.offset(inText: position - $0.start)) }
    }

    /// `position`, or the start of the character it is inside, or with `up` the end.
    func rounded(_ position: Int, up: Bool = false) -> Int {
        guard let piece = pieces.last(where: { $0.start <= position }) else { return position }
        let character = TextLayoutEngine.clusterRange(in: piece.source.text as NSString, at: position - piece.start)
        let isInside = position > piece.start + character.location
        return piece.start + (up && isInside ? NSMaxRange(character) : character.location)
    }
}
