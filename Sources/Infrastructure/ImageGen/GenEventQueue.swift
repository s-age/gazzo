import Foundation
import Contract

// MARK: - Per-job event queue (both SDEngine variants reference the type)

/// The rendezvous between the generation worker thread (producer: progress
/// steps, then exactly one terminal chunk) and the divert loop's `nextEvent`
/// reads (consumer, strictly sequential). `@unchecked Sendable`: every field
/// is guarded by `lock`.
final class GenEventQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var buffered: [ImageGenChunk] = []
    private var waiter: CheckedContinuation<ImageGenChunk, Never>?

    /// Producer side — from the worker thread, the progress trampoline, or
    /// the cancellation handler. Resumes a parked consumer directly, buffers
    /// otherwise.
    func push(_ chunk: ImageGenChunk) {
        lock.lock()
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: chunk)
        } else {
            buffered.append(chunk)
            lock.unlock()
        }
    }

    /// Consumer side — one pending read at a time (the loop is sequential).
    func next() async -> ImageGenChunk {
        await withCheckedContinuation { continuation in
            lock.lock()
            if buffered.isEmpty {
                waiter = continuation
                lock.unlock()
            } else {
                let chunk = buffered.removeFirst()
                lock.unlock()
                continuation.resume(returning: chunk)
            }
        }
    }
}
