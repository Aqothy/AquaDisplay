import CoreGraphics
import Foundation
import Synchronization

actor LayoutQueue {
    struct PrepareRequest: Sendable {
        let item: any DisplayItem
        let key: LayoutKey
        let context: DisplayContext
        var previous: DisplayPreviousPrepared?

        func prepare() -> PreparedEntry {
            PreparedEntry(
                itemID: item.id, key: key,
                content: item.prepare(for: key.constraint, context: context, previous: previous))
        }
    }

    enum Work: Sendable {
        case prepare(PrepareRequest)
        case expandAndPrepare(
            source: any ExpandableDisplayItem,
            sourceVersion: Int,
            constraint: DisplaySizeConstraint,
            context: DisplayContext)
    }

    /// A placeholder's items, prepared for `constraint` and `themeVersion`. They have no keys yet:
    /// their content versions are given when the controller splices them in.
    struct Expansion: Sendable {
        let source: any ExpandableDisplayItem
        let sourceVersion: Int
        let items: [any DisplayItem]
        let prepared: [any DisplayPreparedItem]
        let constraint: DisplaySizeConstraint
        let themeVersion: Int
    }

    enum Result: Sendable {
        case prepared(PreparedEntry)
        case expanded(Expansion)
    }

    struct Job: Sendable {
        let id: String
        let work: Work
        let priority: Int
    }

    private enum WorkKey: Equatable {
        case prepare(LayoutKey)
        case expand(
            sourceID: String, sourceVersion: Int, constraint: DisplaySizeConstraint,
            themeVersion: Int)
    }

    private var urgent: [String: Job] = [:]
    // Sorted by descending priority so popLast() takes the nearest item in O(1).
    private var backfillStack: [Job] = []
    // Mutated synchronously on MainActor so rapid pause/resume toggles cannot reorder across actor hops.
    private let backfillPausedBox = Mutex<Bool>(false)
    private let backfillIdleBox = Mutex<(idle: Bool, pendingGeneration: Int)>((true, 0))
    private var latestUrgentGeneration = 0
    private var latestBackfillGeneration = 0
    private var running: [String: WorkKey] = [:]
    private var runningBackfillCount = 0
    private let concurrency: Int
    private let deliver: @Sendable (Result, Bool, Bool) -> Void

    init(concurrency: Int, deliver: @escaping @Sendable (Result, Bool, Bool) -> Void) {
        self.concurrency = max(1, concurrency)
        self.deliver = deliver
    }

    init(concurrency: Int, deliver: @escaping @Sendable (Result, Bool) -> Void) {
        self.init(concurrency: concurrency) { result, isBackfill, _ in deliver(result, isBackfill) }
    }

    nonisolated func setBackfillPaused(_ paused: Bool) {
        backfillPausedBox.withLock { $0 = paused }
    }

    nonisolated func markBackfillPending(generation: Int) {
        backfillIdleBox.withLock { state in
            if generation > state.pendingGeneration { state.pendingGeneration = generation }
            state.idle = false
        }
    }

    nonisolated var isBackfillPaused: Bool {
        backfillPausedBox.withLock { $0 }
    }

    nonisolated var isBackfillIdle: Bool {
        backfillIdleBox.withLock { $0.idle }
    }

    private static func workKey(for work: Work) -> WorkKey {
        switch work {
        case .prepare(let request):
            .prepare(request.key)
        case .expandAndPrepare(let source, let version, let constraint, let context):
            .expand(
                sourceID: source.id, sourceVersion: version, constraint: constraint,
                themeVersion: context.themeVersion)
        }
    }

    /// Queues urgent jobs for `generation`. Work queued for an older generation is dropped, so the
    /// first submission of a generation replaces the queue and later ones add to it, and
    /// submissions older than the newest are ignored. Callers' Tasks can reach the actor out of
    /// order, because it runs queued jobs by priority; the outcome depends only on generations.
    func submit(urgent jobs: [Job], generation: Int) {
        guard generation >= latestUrgentGeneration else { return }
        if generation > latestUrgentGeneration {
            urgent.removeAll(keepingCapacity: true)
            latestUrgentGeneration = generation
        }
        for job in jobs {
            let key = Self.workKey(for: job.work)
            if running[job.id] == key { continue }
            urgent[job.id] = job
        }
        pump()
    }

    func setBackfill(_ jobs: [Job], generation: Int) {
        guard generation >= latestBackfillGeneration else { return }
        latestBackfillGeneration = generation
        backfillStack = jobs
        backfillStack.sort { $0.priority > $1.priority }
        pump()
        updateBackfillIdle()
    }

    func resumeBackfillIfNeeded() {
        pump()
        updateBackfillIdle()
    }

    /// Drops queued work as empty submissions at these generations would, so like them it yields
    /// to newer generations.
    func cancelAll(urgentGeneration: Int, backfillGeneration: Int) {
        submit(urgent: [], generation: urgentGeneration)
        setBackfill([], generation: backfillGeneration)
    }

    private func updateBackfillIdle() {
        let queueEmpty = backfillStack.isEmpty && runningBackfillCount == 0
        let latest = latestBackfillGeneration
        backfillIdleBox.withLock { state in
            state.idle = queueEmpty && latest >= state.pendingGeneration
        }
    }

    private func pump() {
        while running.count < concurrency, let (job, isBackfill) = takeNext() {
            running[job.id] = Self.workKey(for: job.work)
            if isBackfill { runningBackfillCount += 1 }
            let taskPriority: TaskPriority = isBackfill ? .utility : .userInitiated
            Task.detached(priority: taskPriority) { [weak self] in
                let result = Self.perform(job.work)
                await self?.finish(job.id, isBackfill: isBackfill, result)
            }
        }
    }

    private func takeNext() -> (Job, Bool)? {
        if let job = urgent.values.lazy.filter({ self.running[$0.id] == nil }).min(by: {
            $0.priority < $1.priority
        }) {
            urgent[job.id] = nil
            return (job, false)
        }
        // Backfill runs at most 1 .utility job and yields whenever paused or urgent work is active.
        // Because `running` is empty and the urgent check above returned nil, both `urgent` and
        // `running` are guaranteed empty here.
        guard !backfillPausedBox.withLock({ $0 }), running.isEmpty else { return nil }
        return backfillStack.popLast().map { ($0, true) }
    }

    /// Backfill finishing after a pause began is delivered too: the controller holds it until work
    /// resumes, so it isn't redone.
    private func finish(_ id: String, isBackfill: Bool, _ result: Result) {
        running[id] = nil
        if isBackfill { runningBackfillCount = max(0, runningBackfillCount - 1) }
        pump()
        // Before delivering: draining the last result of a wave reads it to start the next one.
        updateBackfillIdle()
        deliver(result, isBackfill, runningBackfillCount == 0)
    }

    private nonisolated static func perform(_ work: Work) -> Result {
        switch work {
        case .prepare(let request):
            return .prepared(request.prepare())
        case .expandAndPrepare(let source, let version, let constraint, let context):
            let items = source.expand(context: context)
            return .expanded(
                Expansion(
                    source: source, sourceVersion: version, items: items,
                    prepared: items.map { $0.prepare(for: constraint, context: context, previous: nil) },
                    constraint: constraint, themeVersion: context.themeVersion))
        }
    }
}
