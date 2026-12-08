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

    enum Result: Sendable {
        case prepared(PreparedEntry)
        case expanded(
            source: any ExpandableDisplayItem,
            sourceVersion: Int,
            items: [any DisplayItem],
            entries: [PreparedEntry])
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
    private let backfillIdleBox = Mutex<Bool>(true)
    private var latestUrgentGeneration = 0
    private var latestBackfillGeneration = 0
    private var running: [String: WorkKey] = [:]
    private var runningBackfillCount = 0
    private let concurrency: Int
    private let deliver: @Sendable (Result, Bool) -> Void

    init(concurrency: Int, deliver: @escaping @Sendable (Result, Bool) -> Void) {
        self.concurrency = max(1, concurrency)
        self.deliver = deliver
    }

    nonisolated func setBackfillPaused(_ paused: Bool) {
        backfillPausedBox.withLock { $0 = paused }
    }

    nonisolated func markBackfillPending() {
        backfillIdleBox.withLock { $0 = false }
    }

    nonisolated var isBackfillIdle: Bool {
        backfillIdleBox.withLock { $0 }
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

    func submit(urgent jobs: [Job], generation: Int, replacingUrgent: Bool) {
        if generation < latestUrgentGeneration { return }
        if generation > latestUrgentGeneration {
            latestUrgentGeneration = generation
        }
        if replacingUrgent {
            urgent.removeAll(keepingCapacity: true)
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

    func cancelAll(urgentGeneration: Int, backfillGeneration: Int) {
        latestUrgentGeneration = max(latestUrgentGeneration, urgentGeneration)
        latestBackfillGeneration = max(latestBackfillGeneration, backfillGeneration)
        urgent.removeAll()
        backfillStack.removeAll()
        updateBackfillIdle()
    }

    private func updateBackfillIdle() {
        let idle = backfillStack.isEmpty && runningBackfillCount == 0
        backfillIdleBox.withLock { $0 = idle }
    }

    private func pump() {
        while running.count < concurrency, let (job, isBackfill, backfillGen) = takeNext() {
            running[job.id] = Self.workKey(for: job.work)
            if isBackfill { runningBackfillCount += 1 }
            let taskPriority: TaskPriority = isBackfill ? .utility : .userInitiated
            Task.detached(priority: taskPriority) { [weak self] in
                let result = Self.perform(job.work)
                await self?.finish(job, isBackfill: isBackfill, backfillGeneration: backfillGen, result)
            }
        }
    }

    private func takeNext() -> (Job, Bool, Int)? {
        if let job = urgent.values.lazy.filter({ self.running[$0.id] == nil }).min(by: {
            $0.priority < $1.priority
        }) {
            urgent[job.id] = nil
            return (job, false, 0)
        }
        // Backfill runs at most 1 .utility job and yields whenever paused or urgent work is active.
        guard !backfillPausedBox.withLock({ $0 }), runningBackfillCount == 0, running.isEmpty else {
            return nil
        }
        while let job = backfillStack.popLast() {
            if urgent[job.id] != nil { continue }
            if running[job.id] == Self.workKey(for: job.work) { continue }
            return (job, true, latestBackfillGeneration)
        }
        return nil
    }

    private func finish(_ job: Job, isBackfill: Bool, backfillGeneration: Int, _ result: Result) {
        running[job.id] = nil
        if isBackfill { runningBackfillCount = max(0, runningBackfillCount - 1) }
        let shouldDeliver: Bool
        if isBackfill, backfillPausedBox.withLock({ $0 }) {
            if backfillGeneration == latestBackfillGeneration {
                backfillStack.append(job)
            }
            shouldDeliver = false
        } else {
            shouldDeliver = true
        }
        pump()
        updateBackfillIdle()
        if shouldDeliver { deliver(result, isBackfill) }
    }

    private nonisolated static func perform(_ work: Work) -> Result {
        switch work {
        case .prepare(let request):
            return .prepared(request.prepare())
        case .expandAndPrepare(let source, let version, let constraint, let context):
            let items = source.expand(context: context)
            let key = LayoutKey(
                contentVersion: 0, constraint: constraint, themeVersion: context.themeVersion)
            let entries = items.map { item in
                PreparedEntry(
                    itemID: item.id, key: key,
                    content: item.prepare(for: constraint, context: context, previous: nil))
            }
            return .expanded(source: source, sourceVersion: version, items: items, entries: entries)
        }
    }
}
