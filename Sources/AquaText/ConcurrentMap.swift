import Dispatch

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
