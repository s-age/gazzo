import Kernel
import Contract

/// Pipeline: `effect(lastExit=nil) ▶ id → SessionRef ▶ Infrastructure.Sessions.resolve ▶ Infrastructure.History.resolveRef ▶ watchSessionPreflightSwitch (file gone → divert into a lightweight vanished-exit) ▶ Infrastructure.History.watch ▶ effect(WatchHandlesState.begin) ▶ Bridge (divert → watchLoopPipe)`
///
/// The open-tab watch's own entry, `Circuit.Sessions.watchSession` —
/// long-running like the agent stream loop: `SessionsViewModel` `dispatch`es
/// it from a per-tab `Task` (`watchTasks`) and observes completion via
/// `WatchHandlesState.handles[id]` (`awaitWatchSettled`, never `kernel.call`,
/// which is test-only now) — `SessionsCircuit.watchSession` itself
/// fire-and-forgets this pipe into a detached `Task` (see that method's doc
/// comment in `Sources/Circuit/Circuit.swift`) so the serial `CommandBus` is
/// never parked for the watch's whole lifetime. Feat: reflecting external
/// updates.
package func watchSessionPipe(_ id: SessionID) -> Pipe<SessionID, Void> {
    pipeline(note: "head: the session id enters (SessionsViewModel's per-tab watch Task)") {
        (_: Kernel, id: SessionID) -> Verb<SessionRef> in
        .next(.id(id))
    }
    .effect(note: "clear the previous exit reason — a throw below leaves it nil, letting Presentation's watchDidFinish fall back to .failed") { kernel, _ in
        await kernel.buffer.mutate(WatchHandlesState.self) {
            $0.lastExit[id] = nil
        }
    }
    .pipe(Callable.Infrastructure.Sessions.resolve)
    .pipe(note: "Switch: not-found is fatal here (sessionResolveMissSwitch)") {
        (_: Kernel, meta: SessionMeta?) -> Verb<SessionMeta> in
        sessionResolveMissSwitch(ref: .id(id), meta: meta)
    }
    .map(note: "build the resolveRef payload from the resolved record") { meta in
        ResolveHistoryRefPayload(id: meta.id, scope: .project(meta.cwd), sweepsAll: true)
    }
    .pipe(Callable.Infrastructure.History.resolveRef)
    .pipe(note: "Switch: preflight (watchSessionPreflightSwitch — this caller's own translation of HydrationPreflightSwitch's decision; the Switch selects only — no handle exists yet to release, so the lightweight exit pipe has no unwatch tap)",
          divertsTo: ["Circuit.Sessions.watchPreflightVanishedExit"]) {
        (_: Kernel, ref: SessionFileRef?) -> Verb<SessionFileRef> in
        watchSessionPreflightSwitch(id: id, ref: ref)
    }
    .pipe(Callable.Infrastructure.History.watch)
    .pipe(note: "Switch: not-found is fatal here (historyWatchMissSwitch; a narrow race past the preflight, mid-arm)") {
        (_: Kernel, handle: WatchHandle?) -> Verb<WatchHandle> in
        historyWatchMissSwitch(id: id, handle: handle)
    }
    .map(note: "→ WatchCursor (handle + session id — the captured id; identity travels as a parameter)") {
        WatchCursor(id: id, handle: $0)
    }
    .effect(note: "publish the watch's handle into WatchHandlesState") { kernel, cursor in
        await kernel.buffer.mutate(WatchHandlesState.self) {
            $0.begin(cursor.handle, for: cursor.id)
        }
    }
    .pipe(note: "enter the shared Bridge into the watch loop", divertsTo: ["Circuit.Sessions.watchLoop"]) {
        (_: Kernel, cursor: WatchCursor) -> Verb<Void> in
        .divert(Diversion(watchLoopBridgePipe(), cursor))
    }
    .seal()
}

/// The lightweight vanished-exit `watchSessionPreflightSwitch` diverts into —
/// the same effect+abort shape as `cleanupWatchPipe` (`WatchLoop.swift`), but
/// with no `Infrastructure.History.unwatch` tap: no `WatchHandle` exists yet
/// (the file vanished before `Infrastructure.History.watch` was ever
/// called), so there is nothing to release.
package func watchPreflightVanishedExitPipe(_ id: SessionID) -> Pipe<SessionID, Void> {
    pipeline(note: "head: the SessionID enters (watchSessionPipe's own preflight, before any WatchHandle exists)") {
        (_: Kernel, id: SessionID) -> Verb<SessionID> in
        .next(id)
    }
    .effect(note: "lastExit=.vanished (no unwatch tap — unlike cleanupWatchPipe, no handle exists yet)") { kernel, id in
        await kernel.buffer.mutate(WatchHandlesState.self) {
            $0.lastExit[id] = .vanished
        }
    }
    .pipe(note: "vanished-exit — ends here, the watch never started") {
        (_: Kernel, _: SessionID) -> Verb<Void> in
        .abort(())
    }
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func watchManagedSession(_ kernel: Kernel, _ id: SessionID) async throws {
    try await kernel.run(watchSessionPipe(id), id)
}
