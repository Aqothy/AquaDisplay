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

    private typealias Command = @Sendable (isolated LayoutQueue) -> Void

    private let mailbox = Mutex<[Command]>([])
    private var urgent: [String: Job] = [:]
    // Sorted by descending priority so popLast() takes the nearest item in O(1).
    private var backfillStack: [Job] = []
    // Mutated synchronously on MainActor so rapid pause/resume toggles cannot reorder across actor hops.
    private let backfillPausedBox = Mutex<Bool>(false)
    private var latestUrgentGeneration = 0
    private var latestBackfillGeneration = 0
    private var running: [String: WorkKey] = [:]
    private var runningBackfillCount = 0
    private let concurrency: Int
    private let deliver: @Sendable (Result, Bool, Bool, Int?) -> Void

    init(concurrency: Int, deliver: @escaping @Sendable (Result, Bool, Bool, Int?) -> Void) {
        self.concurrency = max(1, concurrency)
        self.deliver = deliver
    }

    nonisolated func setBackfillPaused(_ paused: Bool) {
        backfillPausedBox.withLock { $0 = paused }
    }

    nonisolated var isBackfillPaused: Bool {
        backfillPausedBox.withLock { $0 }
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

    nonisolated func enqueueUrgent(_ jobs: [Job], generation: Int) {
        enqueue { $0.submit(urgent: jobs, generation: generation) }
    }

    nonisolated func enqueueBackfill(_ jobs: [Job], generation: Int) {
        enqueue { $0.setBackfill(jobs, generation: generation) }
    }

    nonisolated func enqueueResumeBackfill() {
        enqueue { $0.pump() }
    }

    /// Drops the work that waits.
    nonisolated func enqueueCancelAll(urgentGeneration: Int, backfillGeneration: Int) {
        enqueueUrgent([], generation: urgentGeneration)
        enqueueBackfill([], generation: backfillGeneration)
    }

    /// Commands run in the order they were sent, whichever of the tasks reaches the actor first: that one
    /// runs them all.
    private nonisolated func enqueue(_ command: @escaping Command) {
        mailbox.withLock { $0.append(command) }
        Task(priority: .userInitiated) { [weak self] in await self?.drainMailbox() }
    }

    /// Not private, so that tests can wait for the commands sent so far.
    func drainMailbox() {
        for command in mailbox.withLock({ exchange(&$0, with: []) }) { command(self) }
    }

    var isIdle: Bool { urgent.isEmpty && running.isEmpty && backfillStack.isEmpty }

    /// Queues urgent jobs for `generation`: the first of a generation replace what waits, later ones add to it.
    private func submit(urgent jobs: [Job], generation: Int) {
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

    private func setBackfill(_ jobs: [Job], generation: Int) {
        latestBackfillGeneration = generation
        backfillStack = jobs
        backfillStack.sort { $0.priority > $1.priority }
        pump()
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
        let completedKey = running.removeValue(forKey: id)
        if isBackfill {
            runningBackfillCount = max(0, runningBackfillCount - 1)
        } else if let completedKey {
            backfillStack.removeAll { $0.id == id && Self.workKey(for: $0.work) == completedKey }
        }
        pump()
        let backfillStopped = runningBackfillCount == 0
        let finishedGeneration =
            backfillStopped && backfillStack.isEmpty && latestBackfillGeneration > 0
            ? latestBackfillGeneration : nil
        deliver(result, isBackfill, backfillStopped, finishedGeneration)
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
                    prepared: concurrentMap(items) { $0.prepare(for: constraint, context: context, previous: nil) },
                    constraint: constraint, themeVersion: context.themeVersion))
        }
    }
}
