import Dispatch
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

/// Does the first, and as many of the others as it can start within `seconds`.
package func concurrentMap<T: Sendable, R>(
    _ input: [T], startingWithin seconds: Double, _ transform: @Sendable (T) -> R
) -> [R] {
    let end = ContinuousClock.now + .seconds(seconds)
    return concurrentMap(Array(input.enumerated())) {
        $0.offset == 0 || ContinuousClock.now < end ? transform($0.element) : nil
    }.compactMap { $0 }
}

/// Does all for `seconds` at most. What takes longer is `nil`, and goes to `late` once it is done, on another thread.
package func concurrentMap<T: Sendable, R: Sendable>(
    _ input: [T], for seconds: Double, _ transform: @escaping @Sendable (T) -> R, late: @escaping @Sendable (R) -> Void
) -> [R?] {
    let results = Mutex<[R?]?>(Array(repeating: nil, count: input.count))
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInteractive).async {
        DispatchQueue.concurrentPerform(iterations: input.count) { index in
            let result = transform(input[index])
            let isLate = results.withLock { results in
                results?[index] = result
                return results == nil
            }
            if isLate { late(result) }
        }
        done.signal()
    }
    _ = done.wait(timeout: .now() + seconds)
    return results.withLock { exchange(&$0, with: nil) } ?? []
}
