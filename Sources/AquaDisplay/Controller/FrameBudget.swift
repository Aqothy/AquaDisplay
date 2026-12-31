import AquaText
import Dispatch
import Synchronization

/// How long a frame waits for its layout and drawing together.
///
/// Both are done within the frame, so that the reader never sees an empty item. But while the reader scrolls, work that takes
/// longer than half of a frame, such as a message of a megabyte, is left empty and shown once it is ready.
struct FrameBudget: Equatable {
    private let deadline: DispatchTime?

    /// Waits for as long as it takes.
    static let unlimited = FrameBudget(deadline: nil)

    /// From now on.
    static func seconds(_ seconds: Double) -> FrameBudget { FrameBudget(deadline: .now() + seconds) }

    /// Runs `transform` on every core. The results that aren't there in time are `nil`, and go to `late`, which is called on
    /// other threads.
    func map<T: Sendable, R: Sendable>(
        _ input: [T], _ transform: @escaping @Sendable (T) -> R, late: @escaping @Sendable (R) -> Void
    ) -> [R?] {
        guard let deadline, !input.isEmpty else { return concurrentMap(input, transform) }
        let run = Run<R>(count: input.count)
        DispatchQueue.global(qos: .userInteractive).async {
            DispatchQueue.concurrentPerform(iterations: input.count) { index in
                let result = transform(input[index])
                if !run.finish(index, result) { late(result) }
            }
            run.done.signal()
        }
        _ = run.done.wait(timeout: deadline)
        return run.takeResults()
    }

    private final class Run<R: Sendable>: Sendable {
        let done = DispatchSemaphore(value: 0)
        /// `nil` once the frame has gone on.
        private let results: Mutex<[R?]?>

        init(count: Int) { results = Mutex(Array(repeating: nil, count: count)) }

        /// Returns `false` if it is too late.
        func finish(_ index: Int, _ result: R) -> Bool {
            results.withLock { results in
                results?[index] = result
                return results != nil
            }
        }

        func takeResults() -> [R?] { results.withLock { exchange(&$0, with: nil) } ?? [] }
    }
}
