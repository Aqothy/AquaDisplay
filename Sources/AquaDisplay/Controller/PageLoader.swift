/// Loads the pages at one edge of a list, one at a time, for as long as that edge is near.
@MainActor final class PageLoader {
    private enum State { case ready, loading, failed, finished }

    var load: DisplayPageLoad? { didSet { reset() } }
    private var state = State.ready
    private var task: Task<Void, Never>?

    nonisolated deinit { task?.cancel() }

    /// Starts over, as for another list. A page still on its way is dropped.
    func reset() {
        task?.cancel()
        task = nil
        state = .ready
    }

    /// Loads a page if one is due. `viewportMoved` when that, and not a change to the items, may have brought the edge
    /// near or taken it away.
    func loadIfNeeded(
        viewportMoved: Bool, isNear: @escaping @MainActor () -> Bool,
        insert: @escaping @MainActor ([any DisplayItem]) -> Void
    ) {
        if state == .failed, viewportMoved, !isNear() { state = .ready }
        guard let load, state == .ready, isNear() else { return }
        state = .loading
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let page = try? await load()
            guard !Task.isCancelled, let self else { return }
            // The reader who already left can have it load again by coming back.
            guard let page else { return state = isNear() ? .failed : .ready }
            state = page.isEmpty ? .finished : .ready
            // The edge can still be near after this, which loads the next page.
            if !page.isEmpty { insert(page) }
        }
    }
}
