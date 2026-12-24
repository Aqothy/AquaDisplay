/// How far each item is from the start of the text. Only UIKit's text input asks, for the place of a selection, and
/// knowing the length of an item can mean making its text. So it is known only up to the furthest item asked for.
struct SelectableSpans: Sendable {
    private var starts = [0]

    /// The sum of the spans of the items in `range`.
    mutating func sum(in range: Range<Int>, span: (Int) -> Int) -> Int {
        guard !range.isEmpty else { return 0 }
        while starts.count <= range.upperBound {
            let index = starts.count - 1
            starts.append(starts[index] + span(index))
        }
        return starts[range.upperBound] - starts[range.lowerBound]
    }

    /// Call when any item but the first `count` has changed.
    mutating func forget(after count: Int) {
        if starts.count > count + 1 { starts.removeSubrange((count + 1)...) }
    }
}
