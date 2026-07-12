import Kernel
import Contract

/// Pipeline: `id → SessionRef ▶ Infrastructure.Sessions.resolve ▶ Compute.Sessions.renamedMeta (name overwritten, trimmed, blank -> nil) ▶ Infrastructure.Sessions.save (tap) ▶ buffer.write(SessionsState.upsert)`
///
/// The Sessions row's "Rename" context-menu affordance: Presentation
/// collects the new name via an inline prompt and dispatches this with just
/// the id + raw text. No streaming guard (unlike `deleteSessionPipe`) —
/// renaming only overwrites metadata, so it is safe to run against a
/// `.streaming` session; the live stream loop never touches `SessionMeta`.

// MARK: - The pipe

/// The pipeline as a value — the payload is captured (`id` both resolves the
/// current record and keys the buffer replace; `name` folds into it).
package func renameSessionPipe(_ payload: RenameSessionPayload) -> Pipe<RenameSessionPayload, SessionMeta> {
    pipeline(note: "id -> SessionRef") {
        (kernel: Kernel, payload: RenameSessionPayload) -> Verb<SessionRef> in
        .next(.id(payload.id))
    }
    .pipe(Callable.Infrastructure.Sessions.resolve)           // SessionRef -> SessionMeta?
    .pipe(note: "Switch: not-found is fatal here (sessionResolveMissSwitch)") {
        (_: Kernel, meta: SessionMeta?) -> Verb<SessionMeta> in
        sessionResolveMissSwitch(ref: .id(payload.id), meta: meta)
    }
    .map(note: "pair the resolved record with the collected name") { meta in
        RenamedMetaComputePayload(meta: meta, name: payload.name)
    }
    .pipe(Callable.Compute.Sessions.renamedMeta)              // -> SessionMeta (name overwritten, trimmed, blank -> nil)
    .tap(Callable.Infrastructure.Sessions.save, note: "persist the renamed record")
    .effect(note: "upsert the renamed record into SessionsState.sessions (activity order kept — a rename never touches lastResumedAt)") { kernel, meta in
        await kernel.buffer.mutate(SessionsState.self) {
            $0.upsert(meta)
        }
    }
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func renameSession(_ kernel: Kernel, _ payload: RenameSessionPayload) async throws {
    try await kernel.run(renameSessionPipe(payload), payload)
}
