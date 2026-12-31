import AquaText
import Foundation

// A selection's ends are an item and an offset into its text, so text added after them moves nothing. When the text
// before an end changes, the end moves back to where it does. A placeholder's text goes on in the items it becomes.
//
// UIKit must hear of a change to the selected text before and after it, and closes the edit menu each time. So it only
// hears of real ones.
extension DisplayController {
    struct SelectionEdit {
        /// Where the change puts the selection and the drag's anchor, until it is made.
        var ends: (selection: DisplaySelection?, dragAnchor: DisplaySelection?)?
        var changesText = false
        var redraws = false
    }

    struct PendingSplice {
        let range: Range<Int>
        let items: [any DisplayItem]
        var prepared: [String: any DisplayPreparedItem] = [:]
    }

    /// Call before a mutation, and ``finishSelectionEdit()`` after it.
    func beginSelectionEdit(_ splice: @autoclosure () -> PendingSplice) {
        guard selection != nil || dragAnchor != nil else { return }
        let splice = splice()
        var edit = pendingSelectionEdit ?? SelectionEdit()
        var movesBack = false
        let newAnchor = dragAnchor.flatMap { landing(of: $0, splice, &movesBack) }
        movesBack = false
        var new = selection.flatMap { landing(of: $0, splice, &movesBack) }
        if hasNonEmptySelection, new?.isEmpty == true { new = nil }
        edit.ends = (new, newAnchor)
        if !edit.changesText, hasNonEmptySelection, movesBack || new.map({ changesItems(before: $0, splice) }) ?? true
        {
            host?.selectedTextWillChange()
            edit.changesText = true
        }
        pendingSelectionEdit = edit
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
        var new = selection.map(clamped)
        if hadText, new?.isEmpty == true { new = nil }
        edit.ends = (new, dragAnchor.map(clamped))
        pendingSelectionEdit = edit
        finishSelectionEdit()
    }

    /// The host hears of the outcome when the outermost ``updating(_:)`` ends.
    func finishSelectionEdit() {
        guard var edit = pendingSelectionEdit else { return }
        if let ends = edit.ends {
            edit.ends = nil
            dragAnchor = ends.dragAnchor
            if ends.selection != selection {
                let had = selection != nil
                selection = ends.selection
                if had != (selection != nil) { syncBackfillPause() }
                edit.redraws = true
            }
        }
        pendingSelectionEdit = updateDepth == 0 ? nil : edit
        guard updateDepth == 0 else { return }
        if edit.changesText { host?.selectedTextDidChange() }
        if edit.redraws { host?.setNeedsSelectionDisplay() }
    }

    private func landing(
        of selection: DisplaySelection, _ splice: PendingSplice, _ movesBack: inout Bool
    ) -> DisplaySelection? {
        guard let anchor = landing(of: selection.anchor, splice, &movesBack),
            let focus = landing(of: selection.focus, splice, &movesBack)
        else { return nil }
        return DisplaySelection(anchor: anchor, focus: focus)
    }

    private func landing(of position: TextPosition, _ splice: PendingSplice, _ movesBack: inout Bool) -> TextPosition? {
        guard let index = itemIndex.index(for: position.itemID) else { return nil }
        guard splice.range.contains(index) else { return position }
        let item = items[index]
        let isPlaceholder = item is any ExpandableDisplayItem
        guard
            let first = splice.items.firstIndex(where: { $0.id == item.id })
                ?? splice.items.firstIndex(where: { isPlaceholder && $0.groupID == item.groupID })
        else { return nil }
        if splice.items[first].id == item.id, splice.items[first].isContentEqual(to: item) { return position }
        guard let old = isSelectable(at: index) ? selectionSource(ofItemAt: index) : nil else { return nil }
        let end = old.offsetInText(position.offset)
        var (text, last) = ("", nil as (id: String, source: SelectionSource, start: Int)?)
        for item in splice.items[first...] {
            guard let source = source(of: item, prepared: splice.prepared) else { continue }
            if last != nil { text += "\n" }
            let start = text.utf16.count
            guard start <= min(end, TextDiff.firstDifferingUTF16(old.text, text)) else { break }
            last = (item.id, source, start)
            text += source.text
        }
        guard let last else { return nil }
        // On a whole character, as a mark or an emoji that arrives can join the one before it.
        let same = min(end, TextDiff.firstDifferingUTF16(old.text, text)) - last.start
        let offset = TextLayoutEngine.clusterRange(in: last.source.text as NSString, at: same).location
        if last.start + offset < end { movesBack = true }
        return TextPosition(itemID: last.id, offset: last.source.offset(inText: offset))
    }

    /// Whether any but the last of the selected items change, if the selection goes to `landing`.
    private func changesItems(before landing: DisplaySelection, _ splice: PendingSplice) -> Bool {
        let range = splice.range
        guard let (start, end) = orderedSelection(), range.lowerBound <= end.index, start.index < end.index,
            start.index < range.upperBound
        else { return false }
        let old = range.clamped(to: start.index..<end.index)
        let isForward = itemIndex.ids[start.index] == selection?.anchor.itemID
        func index(of position: TextPosition) -> Int? { splice.items.firstIndex { $0.id == position.itemID } }
        let first = index(of: isForward ? landing.anchor : landing.focus) ?? 0
        let last = index(of: isForward ? landing.focus : landing.anchor) ?? splice.items.count
        let new = splice.items[first..<max(first, last)]
        if old.count == new.count, zip(items[old], new).allSatisfy({ $1.isContentEqual(to: $0) }) { return false }
        return old.compactMap { isSelectable(at: $0) ? selectionSource(ofItemAt: $0)?.text : nil }
            != new.compactMap { source(of: $0, prepared: splice.prepared)?.text }
    }

    private func source(of item: any DisplayItem, prepared: [String: any DisplayPreparedItem]) -> SelectionSource? {
        guard let selectable = item as? any SelectableDisplayItem, selectable.isSelectable else { return nil }
        if let rendered = (item as? any ExpandableDisplayItem)?.renderedSelectableText(context: context) {
            return SelectionSource(rendered: rendered, of: item, context: context)
        }
        if let prepared = prepared[item.id] as? any SelectablePreparedItem {
            return SelectionSource(text: prepared.selectableString)
        }
        return selectable.selectableText(context: context).map(SelectionSource.init(text:))
    }
}
