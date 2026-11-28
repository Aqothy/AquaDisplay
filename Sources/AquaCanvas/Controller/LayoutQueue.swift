import CoreGraphics
import Foundation
import Synchronization

public actor LayoutQueue {
    public struct PrepareRequest: Sendable {
        public let item: any CanvasItem
        public let key: LayoutKey
        public let style: TextStyle
        public let previous: (any CanvasPreparedItem)?
        public let visualKey: Int

        public init(
            item: any CanvasItem,
            key: LayoutKey,
            style: TextStyle,
            previous: (any CanvasPreparedItem)? = nil,
            visualKey: Int = 0
        ) {
            self.item = item
            self.key = key
            self.style = style
            self.previous = previous
            self.visualKey = visualKey
        }
    }

    public enum Work: Sendable {
        case prepare(PrepareRequest)
        case expandAndPrepare(
            source: any ExpandableCanvasItem,
            sourceVersion: Int,
            width: CGFloat,
            style: TextStyle)
    }

    public enum Result: Sendable {
        case prepared(PreparedEntry)
        case expanded(
            source: any ExpandableCanvasItem,
            sourceVersion: Int,
            items: [any CanvasItem],
            entries: [PreparedEntry])
    }

    public struct Job: Sendable {
        public let id: String
        public let work: Work
        public let priority: Int

        public init(id: String, work: Work, priority: Int) {
            self.id = id
            self.work = work
            self.priority = priority
        }
    }

    private enum WorkKey: Equatable {
        case prepare(key: LayoutKey, visualKey: Int)
        case expand(sourceID: String, sourceVersion: Int, width: CGFloat, styleVersion: Int)
    }

    private var urgent: [String: Job] = [:]
    // Sorted by descending priority so popLast() takes the nearest item in O(1).
    private var backfillStack: [Job] = []
    // Mutated synchronously on MainActor so rapid pause/resume toggles cannot reorder across actor hops.
    private let backfillPausedBox = Mutex<Bool>(false)
    private var latestUrgentGeneration = 0
    private var running: [String: WorkKey] = [:]
    private var runningBackfillCount = 0
    private let concurrency: Int
    private let deliver: @Sendable (Result, Bool) -> Void

    public init(concurrency: Int, deliver: @escaping @Sendable (Result, Bool) -> Void) {
        self.concurrency = concurrency
        self.deliver = deliver
    }

    public nonisolated func setBackfillPaused(_ paused: Bool) {
        backfillPausedBox.withLock { $0 = paused }
    }

    private static func workKey(for work: Work) -> WorkKey {
        switch work {
        case .prepare(let request):
            .prepare(key: request.key, visualKey: request.visualKey)
        case .expandAndPrepare(let source, let version, let width, let style):
            .expand(sourceID: source.id, sourceVersion: version, width: width, styleVersion: style.version)
        }
    }

    public func submit(urgent jobs: [Job], generation: Int, replacingUrgent: Bool) {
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

    public func setBackfill(_ jobs: [Job]) {
        backfillStack = jobs.sorted { $0.priority > $1.priority }
        pump()
    }

    public func resumeBackfillIfNeeded() {
        pump()
    }

    public func cancelAll() {
        latestUrgentGeneration &+= 1
        urgent.removeAll()
        backfillStack.removeAll()
    }

    private func pump() {
        while running.count < concurrency, let (job, isBackfill) = takeNext() {
            running[job.id] = Self.workKey(for: job.work)
            if isBackfill { runningBackfillCount += 1 }
            let taskPriority: TaskPriority = isBackfill ? .utility : .userInitiated
            Task.detached(priority: taskPriority) { [weak self] in
                let result = Self.perform(job.work)
                await self?.finish(job, isBackfill: isBackfill, result)
            }
        }
    }

    private func takeNext() -> (Job, Bool)? {
        if let job = urgent.values.lazy.filter({ self.running[$0.id] == nil }).min(by: { $0.priority < $1.priority }) {
            urgent[job.id] = nil
            return (job, false)
        }
        // Backfill runs at most 1 .utility job and yields whenever paused or urgent work is active.
        guard !backfillPausedBox.withLock({ $0 }), runningBackfillCount == 0, running.isEmpty else {
            return nil
        }
        while let job = backfillStack.popLast() {
            if urgent[job.id] != nil { continue }
            if running[job.id] == Self.workKey(for: job.work) { continue }
            return (job, true)
        }
        return nil
    }

    private func finish(_ job: Job, isBackfill: Bool, _ result: Result) {
        running[job.id] = nil
        if isBackfill { runningBackfillCount = max(0, runningBackfillCount - 1) }
        if isBackfill, backfillPausedBox.withLock({ $0 }) {
            backfillStack.append(job)
        } else {
            deliver(result, isBackfill)
        }
        pump()
    }

    private nonisolated static func perform(_ work: Work) -> Result {
        switch work {
        case .prepare(let request):
            let prepared = request.item.prepare(
                width: request.key.width, style: request.style, previous: request.previous)
            let entry = PreparedEntry(itemID: request.item.id, key: request.key, content: prepared)
            return .prepared(entry)
        case .expandAndPrepare(let source, let version, let width, let style):
            let items = source.expand(style: style)
            let key = LayoutKey(contentVersion: 0, width: width, styleVersion: style.version)
            let entries = items.map { item in
                PreparedEntry(
                    itemID: item.id, key: key, content: item.prepare(width: width, style: style, previous: nil))
            }
            return .expanded(source: source, sourceVersion: version, items: items, entries: entries)
        }
    }
}
