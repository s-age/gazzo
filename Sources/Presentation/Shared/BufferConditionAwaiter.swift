import Foundation
import Observation
import Kernel

/// A `Task`-side wait for a `kernel.buffer` state to satisfy a predicate —
/// the general form of the "pending-marker settle" idiom
/// (`SpyViewModel.selectSession`/`selectionDidSettle`): a `Task` that has no
/// `View` re-render to ride needs its
/// own way to notice a buffer write, since `Buffer` (`swift-kernelee`) only
/// exposes synchronous `read`/`mutate` — no `AsyncSequence` of changes, and
/// `@Observable`'s tracking is SwiftUI's redraw mechanism, not a `Task`
/// awaitable on its own.
///
/// This is the arm-and-launch floor's completion primitive: a `dispatch`
/// arms a long-running Circuit saga and returns immediately; the
/// Presentation `Task` then `dispatch`es and awaits this function against the
/// buffer state the saga's own terminal transition publishes into
/// (`ActiveRunsState.handles[id] == nil`, `WatchHandlesState.lastExit[id]`,
/// `ModelDownloadState.phase` reaching a terminal case, …) — every
/// arm-and-launch site's completion signal is a buffer write.
///
/// Checks the CURRENT value first — a caller that dispatches, then happens to
/// get scheduled again only after the saga already settled (a fast saga, or a
/// `Task` that yielded first), must resolve immediately rather than missing
/// the one `onChange` tick that already fired before this function was ever
/// called.
///
/// Returns `true` once `predicate` holds, `false` if the calling `Task` is
/// cancelled first or `timeout` elapses first — never throws: a timed-out or
/// cancelled wait is exactly as "not yet settled" as one that simply hasn't
/// happened, and every real call site already treats "did it settle" as a
/// plain boolean/Optional check (`arch-presentation`'s `try?`-drops-the-throw
/// idiom applied to a wait as well).
@MainActor
package func awaitBufferCondition<State>(
    _ kernel: Kernel,
    _ type: State.Type,
    timeout: Duration? = nil,
    until predicate: @escaping @MainActor (State) -> Bool
) async -> Bool {
    if predicate(kernel.buffer.read(type)) { return true }
    if Task.isCancelled { return false }

    let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }

    while true {
        let awoke = await waitForNextBufferChange(kernel: kernel, type: type, deadline: deadline)
        if !awoke { return false }   // cancelled, or the deadline elapsed
        if predicate(kernel.buffer.read(type)) { return true }
        if Task.isCancelled { return false }
        if let deadline, ContinuousClock.now >= deadline { return false }
    }
}

/// One wait cycle: parks until `type`'s store next mutates (`true`), the
/// calling `Task` is cancelled (`false`), or `deadline` passes (`false`) —
/// whichever comes first. A cycle only reports "something changed," never
/// whether the caller's `predicate` now holds; `awaitBufferCondition` re-reads
/// and re-checks itself so this stays a dumb wakeup source.
@MainActor
private func waitForNextBufferChange<State>(
    kernel: Kernel,
    type: State.Type,
    deadline: ContinuousClock.Instant?
) async -> Bool {
    let slot = BufferChangeResumeSlot()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            slot.arm(continuation)
            withObservationTracking {
                _ = kernel.buffer.read(type)
            } onChange: {
                slot.resume(true)
            }
            if let deadline {
                Task { @MainActor in
                    let remaining = deadline - ContinuousClock.now
                    if remaining > .zero {
                        try? await Task.sleep(for: remaining)
                    }
                    slot.resume(false)
                }
            }
        }
    } onCancel: {
        slot.cancel()
    }
}

/// Resumes a single `CheckedContinuation<Bool, Never>` at most once, from
/// whichever of three races wins: `withObservationTracking`'s `onChange`
/// (main actor), a timeout `Task` (main actor), or `withTaskCancellationHandler`'s
/// `onCancel` (an arbitrary, possibly concurrent execution context — per its
/// own documented contract). `onCancel` in particular can fire *before* the
/// `operation` closure even runs (a `Task` cancelled at creation), so the slot
/// must tolerate `cancel()` arriving before `arm(_:)` — `isCancelled` covers
/// that ordering; every method takes the lock, so the three races settle
/// deterministically instead of double-resuming (a `CheckedContinuation`
/// trap) or leaking (never resuming at all).
///
/// `@unchecked Sendable`: every stored access is inside `lock`, so the actual
/// data race the compiler can't see through (an actor hop, or a synchronous
/// `NSLock` critical section) is hand-verified rather than checked — the
/// standard shape for bridging a callback API (`onCancel`) that is
/// `@Sendable` but not actor-isolated into a `CheckedContinuation`.
private final class BufferChangeResumeSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var isCancelled = false

    func arm(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if isCancelled {
            lock.unlock()
            continuation.resume(returning: false)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(_ value: Bool) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: false)
    }
}
