package import Dispatch
import Synchronization

// Maps on every core with the calling thread taking part, for work that has to finish within this frame
// (visible rows to lay out, visible bands to draw). Callers pass thread-safe transforms over Sendable values.
package func concurrentMap<T: Sendable, R>(_ input: [T], _ transform: @Sendable (T) -> R) -> [R] {
    guard input.count > 1 else { return input.map(transform) }
    return Array(unsafeUninitializedCapacity: input.count) { buffer, initializedCount in
        // Each iteration initializes its own element, so the writes never overlap.
        nonisolated(unsafe) let out = buffer
        DispatchQueue.concurrentPerform(iterations: input.count) {
            out.initializeElement(at: $0, to: transform(input[$0]))
        }
        initializedCount = input.count
    }
}

/// Waits until `end` at most. What takes longer is `nil`, and goes to `late` once it is done, on another thread. What
/// `isWanted` no longer when it would begin isn't done, and goes there without a result.
package func concurrentMap<T: Sendable, R: Sendable>(
    _ input: [T], until end: DispatchTime, isWanted: @escaping @Sendable () -> Bool,
    _ transform: @escaping @Sendable (T) -> R, late: @escaping @Sendable (T, R?) -> Void
) -> [R?] {
    let results = Mutex<[R?]?>(Array(repeating: nil, count: input.count))
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInteractive).async {
        DispatchQueue.concurrentPerform(iterations: input.count) { index in
            let result = isWanted() ? transform(input[index]) : nil
            let isLate = results.withLock { results in
                results?[index] = result
                return results == nil
            }
            if isLate { late(input[index], result) }
        }
        done.signal()
    }
    _ = done.wait(timeout: end)
    return results.withLock { exchange(&$0, with: nil) } ?? []
}
