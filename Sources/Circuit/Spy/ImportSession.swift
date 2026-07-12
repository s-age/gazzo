import Kernel
import Contract

/// Pipeline: `id head ▶ buffer.read(SpyState — the current scope) + Infrastructure.History.resolveRef + SpySessionResolution+Switch ▶ Infrastructure.Sessions.requireUnmanaged (tap \.id) ▶ Infrastructure.History.read ▶ Compute.History.summarize ▶ Compute.History.importedMeta ▶ Infrastructure.Sessions.save (tap) ▶ buffer.write(SessionsState.upsert)`
///
/// The dispatch payload carries only the session *id* (+ optional name); the
/// resolve rides the same mechanical shape as `selectSpySessionPipe` (a
/// single head stage reads the current scope via `kernel.buffer.read`, calls
/// the lookup, then the shared `SpySessionResolution+Switch`, keyed off the
/// captured `payload.id`) — with `sweepsAll: false`, unlike select: an import
/// only fires from the spy pane's current listing, so the id must be in that
/// scope. The already-managed guard is
/// `Infrastructure.Sessions.requireUnmanaged` — a disk-fresh store check, not
/// a `SessionsState` read: the buffer is a launch-time snapshot and `~/.gazzo`
/// is shared with the later `GazzoMCP` process, so only the store itself can
/// answer "is this id managed *now*"; a `.tap` on the ref's id (its throw
/// stops the pipe — no wrapper stage needed). The save `.tap` keeps the
/// composed `SessionMeta` flowing through the persist step (the "persist step
/// reads like a chain link" idiom from `PipeBuilder.tap`'s doc), so the final
/// `.effect` has the exact record that was written.

/// The pipeline as a value — the payload is captured (`id` resolves the ref,
/// `name` folds into the persisted `SessionMeta`).
package func importSpySessionPipe(_ payload: ImportSessionPayload) -> Pipe<ImportSessionPayload, SessionMeta> {
    pipeline(note: "read the spy pane's current scope — assemble the resolveRef payload (no whole-root sweep — an import only fires from the current listing)") {
        (kernel: Kernel, _: ImportSessionPayload) -> Verb<ResolveHistoryRefPayload> in
        let scope = await kernel.buffer.read(SpyState.self).scope
        return .next(ResolveHistoryRefPayload(id: payload.id, scope: scope, sweepsAll: false))
    }
    .pipe(Callable.Infrastructure.History.resolveRef)   // ResolveHistoryRefPayload -> SessionFileRef?
    .pipe(note: "Switch: resolve id -> file ref (SpySessionResolution+Switch)") {
        (_: Kernel, ref: SessionFileRef?) -> Verb<SessionFileRef> in
        spySessionResolutionSwitch(id: payload.id, ref: ref)
    }
    .fork(
        pipeline(note: "b1: keep the file ref as-is") {
            (_: Kernel, ref: SessionFileRef) -> Verb<SessionFileRef> in
            .next(ref)
        }.seal(),
        pipeline(note: "b2: guard: refuse to re-import an already-managed session (disk-fresh — throws SessionAlreadyManagedError, which stops the pipe)") {
            (_: Kernel, ref: SessionFileRef) -> Verb<SessionFileRef> in
            .next(ref)
        }
        .map(note: "project the id — requireUnmanaged is an Infrastructure-level id guard, not coupled to this Circuit-level ref DTO") { $0.id }
        .pipe(Callable.Infrastructure.Sessions.requireUnmanaged)
        .seal(),
        note: "A,B — requireUnmanaged runs on the id while the whole file ref flows on; joined as a flat tuple, collapsed below"
    )
    .map(note: "collapse — branch B was the guard only") { $0.0 }
    .pipe(Callable.Infrastructure.History.read)               // SessionFileRef -> SessionRaw?
    .pipe(note: "Switch: not-found is fatal here (historyReadMissSwitch; ref.id == payload.id by construction — resolveRef matched on exactly that id)") {
        (_: Kernel, raw: SessionRaw?) -> Verb<SessionRaw> in
        historyReadMissSwitch(id: payload.id, raw: raw)
    }
    .pipe(Callable.Compute.History.summarize)                 // SessionRaw -> SessionSummary
    .map(note: "build the importedMeta payload") { summary in // SessionSummary -> ImportedMetaComputePayload
        ImportedMetaComputePayload(summary: summary, name: payload.name)
    }
    .pipe(Callable.Compute.History.importedMeta)              // -> SessionMeta
    .tap(Callable.Infrastructure.Sessions.save, note: "persist the managed-session record")
    .effect(note: "upsert into SessionsState.sessions (activity order — importedMeta stamps lastResumedAt to now, so the import floats to the top)") { kernel, meta in
        await kernel.buffer.mutate(SessionsState.self) {
            $0.upsert(meta)
        }
    }
    .seal()
}

/// Executor: no pre-pipe state — the import is fully published by the pipe.
package func importSpySession(_ kernel: Kernel, _ payload: ImportSessionPayload) async throws {
    try await kernel.run(importSpySessionPipe(payload), payload)
}
