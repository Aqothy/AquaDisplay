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

    private enum Command: Sendable {
        case submitUrgent([Job], generation: Int)
        case setBackfill([Job], generation: Int)
        case resumeBackfill
        case cancelAll(urgentGeneration: Int, backfillGeneration: Int)
    }

    private struct MailboxState {
        var commands: [Command] = []
        var isDrainScheduled = false
    }

    private let mailbox = Mutex<MailboxState>(MailboxState())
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

    init(concurrency: Int, deliver: @escaping @Sendable (Result, Bool) -> Void) {
        self.init(concurrency: concurrency) { result, isBackfill, _, _ in deliver(result, isBackfill) }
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
        enqueue(.submitUrgent(jobs, generation: generation))
    }

    nonisolated func enqueueBackfill(_ jobs: [Job], generation: Int) {
        enqueue(.setBackfill(jobs, generation: generation))
    }

    nonisolated func enqueueResumeBackfill() {
        enqueue(.resumeBackfill)
    }

    nonisolated func enqueueCancelAll(urgentGeneration: Int, backfillGeneration: Int) {
        enqueue(.cancelAll(urgentGeneration: urgentGeneration, backfillGeneration: backfillGeneration))
    }

    private nonisolated func enqueue(_ command: Command) {
        let shouldSchedule = mailbox.withLock { s -> Bool in
            s.commands.append(command)
            guard !s.isDrainScheduled else { return false }
            s.isDrainScheduled = true
            return true
        }
        if shouldSchedule {
            Task(priority: .userInitiated) { [weak self] in await self?.drainMailbox() }
        }
    }

    #if DEBUG
        /// Waits until all commands previously enqueued into the FIFO mailbox have been applied.
        func flushMailbox() {
            drainMailbox()
        }
    #endif

    private func drainMailbox() {
        while true {
            let batch = mailbox.withLock { s -> [Command] in
                if s.commands.isEmpty {
                    s.isDrainScheduled = false
                    return []
                }
                let out = s.commands
                s.commands.removeAll(keepingCapacity: true)
                return out
            }
            guard !batch.isEmpty else { return }
            for command in batch {
                switch command {
                case .submitUrgent(let jobs, let generation):
                    submit(urgent: jobs, generation: generation)
                case .setBackfill(let jobs, let generation):
                    setBackfill(jobs, generation: generation)
                case .resumeBackfill:
                    resumeBackfillIfNeeded()
                case .cancelAll(let urgentGeneration, let backfillGeneration):
                    cancelAll(urgentGeneration: urgentGeneration, backfillGeneration: backfillGeneration)
                }
            }
        }
    }

    /// Queues urgent jobs for `generation`. Work queued for an older generation is dropped, so the
    /// first submission of a generation replaces the queue and later ones add to it, and
    /// submissions older than the newest are ignored. Callers' Tasks can reach the actor out of
    /// order, because it runs queued jobs by priority; the outcome depends only on generations.
    private func submit(urgent jobs: [Job], generation: Int) {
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

    private func setBackfill(_ jobs: [Job], generation: Int) {
        guard generation >= latestBackfillGeneration else { return }
        latestBackfillGeneration = generation
        backfillStack = jobs
        backfillStack.sort { $0.priority > $1.priority }
        pump()
    }

    private func resumeBackfillIfNeeded() {
        pump()
    }

    /// Drops queued work as empty submissions at these generations would, so like them it yields
    /// to newer generations.
    private func cancelAll(urgentGeneration: Int, backfillGeneration: Int) {
        submit(urgent: [], generation: urgentGeneration)
        setBackfill([], generation: backfillGeneration)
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
                    prepared: items.map { $0.prepare(for: constraint, context: context, previous: nil) },
                    constraint: constraint, themeVersion: context.themeVersion))
        }
    }
}
