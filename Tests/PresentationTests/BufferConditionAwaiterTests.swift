import Foundation
import Testing
import Kernel
@testable import Presentation

// MARK: - `awaitBufferCondition` — the arm-and-launch completion primitive
//
// A tiny, test-local buffer state stands in for the real
// `ActiveRunsState`/`WatchHandlesState`/… shapes the real arm-and-launch
// sites wait on — the function is generic over the state type, so nothing
// about these four behaviors (already-true / becomes-true / timeout /
// cancellation) depends on which real state is being watched.

private struct CounterState: Sendable {
    var value: Int
}

@MainActor
private func makeKernel(initial: Int) -> Kernel {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(CounterState(value: initial))
    let builder = KernelBuilder()
    return builder.build(buffer: bufferBuilder.build())
}

// MARK: - Already-true: no wait at all

@MainActor
@Test func awaitBufferConditionResolvesImmediatelyWhenTheConditionAlreadyHolds() async {
    let kernel = makeKernel(initial: 5)
    let settled = await awaitBufferCondition(kernel, CounterState.self) { $0.value == 5 }
    #expect(settled)
}

// MARK: - Becomes-true: a later mutation wakes the waiter

@MainActor
@Test func awaitBufferConditionResolvesOnceTheBufferMutatesToSatisfyThePredicate() async {
    let kernel = makeKernel(initial: 0)
    Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(30))
        kernel.buffer.mutate(CounterState.self) { $0.value = 1 }
    }
    let settled = await awaitBufferCondition(kernel, CounterState.self) { $0.value == 1 }
    #expect(settled)
}

/// An intermediate mutation that does NOT satisfy the predicate must not
/// resolve the wait early — `awaitBufferCondition` re-checks the predicate on
/// every wakeup rather than treating "something changed" as "the condition
/// I wanted changed."
@MainActor
@Test func awaitBufferConditionIgnoresAnUnrelatedMutationAndKeepsWaiting() async {
    let kernel = makeKernel(initial: 0)
    Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(20))
        kernel.buffer.mutate(CounterState.self) { $0.value = 7 }   // not the target value
        try? await Task.sleep(for: .milliseconds(20))
        kernel.buffer.mutate(CounterState.self) { $0.value = 3 }   // the target value
    }
    let settled = await awaitBufferCondition(kernel, CounterState.self) { $0.value == 3 }
    #expect(settled)
}

// MARK: - Timeout: the condition never holds

@MainActor
@Test func awaitBufferConditionTimesOutWhenTheConditionNeverHolds() async {
    let kernel = makeKernel(initial: 0)
    let settled = await awaitBufferCondition(
        kernel, CounterState.self, timeout: .milliseconds(40)
    ) { $0.value == 999 }
    #expect(!settled)
}

// MARK: - Cancellation: the caller's own Task is cancelled first

@MainActor
@Test func awaitBufferConditionReturnsFalseWhenTheCallingTaskIsCancelled() async {
    let kernel = makeKernel(initial: 0)
    let waiter = Task { @MainActor () -> Bool in
        await awaitBufferCondition(kernel, CounterState.self) { $0.value == 999 }
    }
    // Cancel before anything could ever satisfy the predicate — the buffer
    // never mutates in this test, so a `false` result can only have come
    // from the cancellation path, not a race with a real settle.
    waiter.cancel()
    let settled = await waiter.value
    #expect(!settled)
}

/// A `Task` cancelled *before* `awaitBufferCondition` is even entered (the
/// `withTaskCancellationHandler`/`operation` ordering race the resume slot's
/// doc comment calls out) must still resolve `false`, not hang forever.
@MainActor
@Test func awaitBufferConditionReturnsFalseWhenAlreadyCancelledAtEntry() async {
    let kernel = makeKernel(initial: 0)
    let waiter = Task { @MainActor () -> Bool in
        try? await Task.sleep(for: .milliseconds(20))
        guard !Task.isCancelled else {
            return await awaitBufferCondition(kernel, CounterState.self) { $0.value == 999 }
        }
        return true
    }
    waiter.cancel()
    let settled = await waiter.value
    #expect(!settled)
}
