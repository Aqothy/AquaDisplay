import Dispatch

// Maps on every core with the calling thread taking part, for work that has to finish within this frame
// (visible rows to lay out, visible bands to draw). Callers pass thread-safe transforms over Sendable values.
func concurrentMap<T: Sendable, R>(_ input: [T], _ transform: @Sendable (T) -> R) -> [R] {
    guard !input.isEmpty else { return [] }
    if input.count == 1 { return [transform(input[0])] }
    var results = [R?](repeating: nil, count: input.count)
    results.withUnsafeMutableBufferPointer { buffer in
        nonisolated(unsafe) let out = buffer
        DispatchQueue.concurrentPerform(iterations: input.count) { out[$0] = transform(input[$0]) }
    }
    return results.compactMap { $0 }
}
