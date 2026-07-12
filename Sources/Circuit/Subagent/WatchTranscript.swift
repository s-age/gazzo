// Scoped import — see LoadConversation.swift/WatchSubagents.swift's own header
// comments: a whole-module `import Foundation` collides Foundation's `Pipe`
// class with Kernel's `Pipe<I, O>`. Only `Date` is needed here.
import struct Foundation.Date
import Kernel
import Contract

/// Pipeline: `effect(WatchHandlesState.lastExit=nil) ▶ resolve SubagentMeta.transcriptPath ▶ Infrastructure.History.watch (.pipe+Switch on its own Optional → wait-vs-vanished) ▶ effect(WatchHandlesState.begin) ▶ Bridge (divert → subagentTranscriptWatchLoopPipe)`
///
/// The subagent-transcript live-tail's own entry, `Circuit.Subagent.watchTranscript` —
/// long-running like `Circuit.Sessions.watchSession`:
/// `SessionsViewModel` `dispatch`es it from a per-tab `Task` and observes
/// completion via `WatchHandlesState.handles[agentID]` (`awaitWatchSettled`,
/// never `kernel.call`, which is test-only now); `SubagentCircuit.watchTranscript`
/// itself fire-and-forgets this pipe into a detached `Task` (see that
/// method's doc comment in `Sources/Circuit/Circuit.swift`), so the serial
/// `CommandBus` is never parked for the watch's whole lifetime.
///
/// Reuses `Infrastructure.History.watch`/`nextChange`/`unwatch` and
/// `WatchHandlesState` directly — the SAME per-file kqueue device and buffer
/// state `watchSessionPipe` uses, keyed by the agentID instead of a managed
/// session's UUID (the two id spaces never collide). Only the RESOLVE half of
/// `watchSessionPipe`'s shape does not apply (a subagent has no managed
/// record, no project-cwd).
///
/// **Preflight differs from `watchSessionPreflightSwitch`**: `meta.json`
/// (and therefore this tab) can exist before Claude Code has written the
/// subagent's own `.jsonl` at all — a fresh tab's FIRST arm attempt racing
/// that window must NOT terminate as `.vanished`
/// (managed sessions' rule: "gone before the watch even started ⇒ vanished").
/// Instead: `Infrastructure.History.watch`'s own miss (`WatchHandle?`, no
/// throw left to catch) is classified by `subagentWatchPreflightSwitch` on
/// whether this transcript has EVER been digested before
/// (`ConversationState.indexedRef[agentID] != nil`) — never seen ⇒ retry
/// (`subagentTranscriptAppearanceWaitPipe`, a short fixed delay then
/// re-enter this pipe — no wiring into the parent's own `subagents/`-directory
/// watch signal); seen before and now gone ⇒ genuinely `.vanished`
/// (`watchPreflightVanishedExitPipe`, reused verbatim from `Sessions/WatchSession.swift`
/// — it is already fully generic over `SessionID`/`WatchHandlesState`).
package func watchTranscriptPipe(_ agentID: SessionID) -> Pipe<SessionID, Void> {
    pipeline(note: "head: the agentID enters (SessionsViewModel's per-tab subagent-transcript watch Task)") {
        (_: Kernel, agentID: SessionID) -> Verb<SessionID> in
        .next(agentID)
    }
    .effect(note: "clear the previous exit reason — shares WatchHandlesState with managed-session watches (an agentID never collides with a real session UUID)") { kernel, agentID in
        await kernel.buffer.mutate(WatchHandlesState.self) {
            $0.lastExit[agentID] = nil
        }
    }
    .pipe(note: "resolve SubagentMeta.transcriptPath directly (no meta known for this agentID means the tab shouldn't exist — abort, nothing to watch)") {
        (kernel: Kernel, agentID: SessionID) -> Verb<SessionFileRef> in
        guard let meta = await kernel.buffer.read(SubagentsState.self).meta(forAgentID: agentID) else {
            return .abort(()) // no meta known for this agentID — the tab shouldn't exist; nothing to watch
        }
        return .next(SessionFileRef(id: agentID, path: meta.transcriptPath, modifiedAt: Date()))
    }
    .pipe(Callable.Infrastructure.History.watch)   // SessionFileRef -> WatchHandle?
    .pipe(note: "assemble the outcome — pair the watch attempt's own result with everSeen (ConversationState.indexedRef[agentID], read alongside; cheap and always computed so the Switch below stays kernel-free)") {
        (kernel: Kernel, handle: WatchHandle?) -> Verb<(WatchHandle?, Bool)> in
        let everSeen = await kernel.buffer.read(ConversationState.self).indexedRef[agentID] != nil
        return .next((handle, everSeen))
    }
    .pipe(note: "Switch: wait-vs-vanished classification (subagentWatchPreflightSwitch — kernel.call elimination: Infrastructure.History.watch's own contract inverted to WatchHandle? for every caller; this is the swallow sibling of WatchSession.swift's fail-fast use of the same symbol)",
          divertsTo: ["Circuit.Subagent.transcriptAppearanceWait", "Circuit.Sessions.watchPreflightVanishedExit"]) {
        (_: Kernel, outcome: (WatchHandle?, Bool)) -> Verb<WatchCursor> in
        subagentWatchPreflightSwitch(agentID: agentID, handle: outcome.0, everSeen: outcome.1)
    }
    .effect(note: "publish the watch's handle into WatchHandlesState") { kernel, cursor in
        await kernel.buffer.mutate(WatchHandlesState.self) {
            $0.begin(cursor.handle, for: cursor.id)
        }
    }
    .pipe(note: "enter the shared Bridge into the loop", divertsTo: ["Circuit.Subagent.transcriptWatchLoop"]) {
        (_: Kernel, cursor: WatchCursor) -> Verb<Void> in
        .divert(Diversion(subagentTranscriptWatchLoopBridgePipe(), cursor))
    }
    .seal()
}

/// Pipeline: `pipe(a short fixed delay) ▶ Bridge-less re-divert into watchTranscriptPipe`
///
/// `watchTranscriptPipe`'s preflight divert target for "this transcript has
/// never appeared on disk yet" — a bounded, framework-guaranteed-O(1)-stack
/// self-divert loop (like every other watch/stream loop here), NOT a
/// terminal exit: no `WatchHandlesState.lastExit` write happens on this path,
/// so the reconciler's gate (`nil`/`.stopped` permits re-arming) never blocks
/// it. Ends only via `Task` cancellation (tab close) — `Task.sleep` surfaces
/// that as a thrown `CancellationError`, propagating out of `kernel.run` to
/// `watchManagedSubagentTranscript`'s `catch`, which excludes cancellation
/// from writing `.failed` (mirrors `watchManagedSubagents`'s own exclusion).
package func subagentTranscriptAppearanceWaitPipe(_ agentID: SessionID) -> Pipe<SessionID, Void> {
    pipeline(note: "head: the agentID enters (watchTranscriptPipe's preflight — the transcript hasn't appeared yet)") {
        (_: Kernel, agentID: SessionID) -> Verb<SessionID> in
        .next(agentID)
    }
    .pipe(note: "a short fixed retry delay, then re-enter the arm pipe (a deliberately simple retry — no per-parent subagents/-directory signal is wired into this loop)",
          divertsTo: ["Circuit.Subagent.watchTranscript"]) {
        (_: Kernel, agentID: SessionID) -> Verb<Void> in
        try await Task.sleep(for: .milliseconds(300))
        return .divert(Diversion(watchTranscriptPipe(agentID), agentID))
    }
    .seal()
}

/// Executor: the pipe publishes the normal-flow exit reason itself
/// (`.vanished`, via the reused `watchPreflightVanishedExitPipe`/
/// `cleanupWatchPipe`); this `catch` settles `.failed` for everything else
/// that can end the loop WITHOUT ever reaching those — mirrors
/// `watchManagedSession`... except `watchManagedSession` has none (its own
/// preflight never throws past the Switch) — this one does, because
/// `Task.sleep`'s cancellation is the loop's own teardown path and must NOT
/// be misread as a failure (mirrors `watchManagedSubagents`'s identical
/// exclusion for the same reason).
package func watchManagedSubagentTranscript(_ kernel: Kernel, _ agentID: SessionID) async throws {
    do {
        try await kernel.run(watchTranscriptPipe(agentID), agentID)
    } catch {
        if !(error is CancellationError) {
            await kernel.buffer.mutate(WatchHandlesState.self) {
                $0.lastExit[agentID] = .failed
            }
        }
        throw error
    }
}
