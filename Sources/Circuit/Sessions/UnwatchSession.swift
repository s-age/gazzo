import Kernel
import Contract

/// Pipeline: `fetch(buffer read WatchHandlesState) ▶ Switch(payload.handle current?) ▶ effect(WatchHandlesState.end(ifCurrent:) + lastExit=.stopped) ▶ tap(Infrastructure.History.unwatch)`
///
/// The user-facing end of one open tab's file watch (tab close, orphan-tab
/// sweep) — a first-class short command, dispatched (unlike `watchSession`,
/// which is `call`-driven), mirroring `Circuit.Agent.stop`'s shape. Feat:
/// reflecting external updates.
///
/// **Ordering is load-bearing — effect BEFORE tap** (mirrors `StopAgent.swift`'s
/// "settle(.stopped) before the SIGTERM" terminal invariant exactly): the
/// moment `.tap(unwatch)` resumes any pending `nextChange` continuation with
/// `.stopped`, the watch loop's own `Task` can race ahead independently
/// (Switch → `.abort(())` → the watch pipe ends → Presentation's
/// `watchDidFinish` reads `lastExit` off the buffer) — and this can complete
/// BEFORE this pipe's own effect (which writes `lastExit = .stopped`)
/// finishes, if the tap ran first. So the effect settles `lastExit` first,
/// so the loop can never observe `lastExit` as anything other than
/// `.stopped` once the tap resumes it.
package func unwatchSessionPipe(_ payload: UnwatchSessionPayload) -> Pipe<UnwatchSessionPayload, Void> {
    pipeline(note: "fetch: read the CURRENT handle for payload.id off WatchHandlesState (a fresh buffer read, not payload.handle — the Switch below compares the two)") {
        (kernel: Kernel, payload: UnwatchSessionPayload) -> Verb<WatchHandle?> in
        .next(await kernel.buffer.read(WatchHandlesState.self).handles[payload.id])
    }
    .pipe(note: "Switch: payload.handle must still be the current one — a mismatch means a newer watch already replaced it (no-op; lastExit is NOT touched here — touching it would overwrite the new watch's own eventual exit reason)") {
        (_: Kernel, current: WatchHandle?) -> Verb<Void> in
        guard current == payload.handle else { return .abort(()) }
        return .next(())
    }
    .effect(note: "settle lastExit=.stopped BEFORE the tap unwatches — see this file's header for why the ordering is load-bearing") { kernel, _ in
        await kernel.buffer.mutate(WatchHandlesState.self) {
            $0.end(payload.id, ifCurrent: payload.handle)
            $0.lastExit[payload.id] = .stopped
        }
    }
    .map(note: "the handle to end (idempotent) — the captured payload.handle, not the flowing Void") { _ in payload.handle }
    .pipe(Callable.Infrastructure.History.unwatch)               // resume any pending nextChange with .stopped (idempotent)
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func unwatchManagedSession(_ kernel: Kernel, _ payload: UnwatchSessionPayload) async throws {
    try await kernel.run(unwatchSessionPipe(payload), payload)
}
