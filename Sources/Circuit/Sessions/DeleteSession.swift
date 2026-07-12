import Kernel
import Contract

/// Pipeline: `payload head ▶ buffer.read(ConversationState) + Compute.Sessions.deleteVerdict + DeleteVerdict+Switch ▶ Infrastructure.Sessions.delete (tap) ▶ buffer.write(SessionsState.remove, ConversationState.removeSession) ▶ Infrastructure.TurnImageCache.sweep (tap) ▶ buffer.write(TurnImagesState prune)`
///
/// The minimal removal path for a stale managed record: a session whose
/// spawn died before Claude Code ever wrote a jsonl has no conversation to
/// resume and nothing useful to keep — this is the delete affordance the
/// Sessions row's "Delete" context-menu item drives.
///
/// Deleting a session that is still `.streaming` would orphan its running
/// `claude` child: the stream loop's `Task` lives in Presentation
/// (`SessionsViewModel.runTasks`), and Circuit never holds process/Task
/// handles to reach it from here. Rather than trying to also stop it from
/// this pipeline, the verdict (`Compute.Sessions.deleteVerdict`, pure and
/// unit-tested in Tests/ComputeTests) refuses outright — the head stage
/// reads the session's `RunStatus` directly (`kernel.buffer.read`), calls the
/// verdict symbol, and the pure `DeleteVerdict+Switch` only translates it
/// onto `.fail` (the id it was keyed on is captured on `payload`, never
/// carried); the dispatch error sink surfaces a clear message, and
/// `SessionsViewModel.stopSession` is the way past it (stop, then delete).

// MARK: - The pipe

package func deleteSessionPipe(_ payload: DeleteSessionPayload) -> Pipe<DeleteSessionPayload, SessionID> {
    pipeline(note: "read the session's RunStatus") {
        (kernel: Kernel, _: DeleteSessionPayload) -> Verb<RunStatus?> in
        .next(await kernel.buffer.read(ConversationState.self).status[payload.id])
    }
    .pipe(Callable.Compute.Sessions.deleteVerdict)   // RunStatus? -> Bool
    .pipe(note: "Switch: refuse while .streaming (DeleteVerdict+Switch)") {
        (_: Kernel, verdict: Bool) -> Verb<SessionID> in
        deleteVerdictSwitch(id: payload.id, verdict: verdict)
    }
    .tap(Callable.Infrastructure.Sessions.delete, note: "remove <root>/sessions/<id>.json (flock-guarded)")
    .effect(note: "remove from SessionsState (remove-by-id) and every ConversationState per-session entry (removeSession)") { kernel, id in
        await kernel.buffer.mutate(SessionsState.self) {
            $0.remove(id)
        }
        await kernel.buffer.mutate(ConversationState.self) {
            $0.removeSession(id)
        }
    }
    .tap(
        Callable.Infrastructure.TurnImageCache.sweep,
        note: "delete <root>/turn-image-cache/<id>/ (kernel.call elimination's file-path cache — images cross the bus as file paths, not bytes) — a no-op if nothing was ever materialized for this session"
    )
    .effect(note: "drop every TurnImagesState entry keyed to this session — the in-memory mirror of the just-swept disk cache") { kernel, id in
        await kernel.buffer.mutate(TurnImagesState.self) {
            $0.results = $0.results.filter { $0.key.sessionID != id }
        }
    }
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes (or refuses) everything itself.
package func deleteSession(_ kernel: Kernel, _ payload: DeleteSessionPayload) async throws {
    try await kernel.run(deleteSessionPipe(payload), payload)
}
