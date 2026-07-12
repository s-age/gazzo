import Kernel
import Contract

/// Pipeline: `id head ▶ buffer.read(ActiveRunsState) + ActiveRunGate+Switch (no handle → abort) ▶ effect(settle(.stopped) — BEFORE the SIGTERM) ▶ Infrastructure.Agent.stop (tap on \.handle) ▶ effect(ActiveRunsState.end)`
///
/// The user-facing Stop, as a first-class short command (dispatched — unlike
/// the three run sagas, which are `call`-driven). Replaces the old path of
/// cancelling the per-session `Task` and riding `readLine`'s cancellation
/// handler; Task cancellation remains only as quit-time teardown
/// (`SessionsViewModel.cancelAllRuns`).
///
/// Ordering is load-bearing: `.stopped` is settled *before*
/// `Infrastructure.Agent.stop` SIGTERMs the child, so the loop's ending
/// verdict — which can only observe the EOF *after* the SIGTERM — finds a
/// terminal status already in place and its `.failed("exited …")` publish is
/// refused by `ConversationState.settle`'s terminal invariant (the backstop).
///
/// The gate is a mechanical buffer read plus a pure Switch part: the head
/// stage reads `ActiveRunsState` directly (`kernel.buffer.read`) and projects
/// the id's handle, then `ActiveRunGate+Switch` (kernel-free) translates "no
/// live run" onto `.abort` — a stale Stop click (the run just ended and the
/// release already cleared the entry) is silently done, not an error. The
/// stop symbol itself is idempotent on the Infrastructure side too (unknown
/// handle → no-op), so the gate+stop pair cannot race into a throw.

// MARK: - The pipe

package func stopAgentPipe(_ id: SessionID) -> Pipe<SessionID, SessionID> {
    pipeline(note: "resolve the live-run handle for id (ActiveRunsState) — no handle → abort via the gate (ActiveRunGate+Switch)") {
        (kernel: Kernel, _: SessionID) -> Verb<StreamCursor> in
        let handle = await kernel.buffer.read(ActiveRunsState.self).handles[id]
        return activeRunGateSwitch(id: id, handle: handle)
    }
    .effect(note: "settle(.stopped) BEFORE the SIGTERM — the EOF the loop verdict reads can only follow it, so .stopped always lands first (ordering = primary defense, settle's terminal invariant = backstop)") { kernel, cursor in
        await kernel.buffer.mutate(ConversationState.self) {
            $0.settle(.stopped, for: cursor.sessionID)
        }
        // The settle-time sweep (see StreamLoop.swift's own call
        // site for the invariant) — a stopped parent can no longer be
        // running any subagent.
        await kernel.buffer.mutate(SubagentsState.self) {
            $0.markAllRunningDone(forParent: cursor.sessionID)
        }
    }
    .fork(
        pipeline(note: "b1: keep the cursor as-is") {
            (_: Kernel, cursor: StreamCursor) -> Verb<StreamCursor> in
            .next(cursor)
        }.seal(),
        pipeline(note: "b2: SIGTERM + reap (idempotent)") {
            (_: Kernel, cursor: StreamCursor) -> Verb<StreamCursor> in
            .next(cursor)
        }
        .map(note: "project the run's handle") { $0.handle }
        .pipe(Callable.Infrastructure.Agent.stop)
        .seal(),
        note: "A,B — Agent.stop runs on the handle while the whole cursor flows on; joined as a flat tuple, collapsed below"
    )
    .map(note: "collapse — branch B was the SIGTERM side effect only") { $0.0 }
    .effect(note: "release the ActiveRuns entry — the run is no longer operable") { kernel, cursor in
        await kernel.buffer.mutate(ActiveRunsState.self) {
            $0.end(cursor.sessionID)
        }
    }
    .map(note: "the stopped session's id flows out (also what the gate's abort carries)") { $0.sessionID }
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func stopAgent(_ kernel: Kernel, _ id: SessionID) async throws {
    try await kernel.run(stopAgentPipe(id), id)
}
