import Kernel
import Contract

/// Pipeline: `id head ▶ buffer.read(SpyState — the current scope) + Infrastructure.History.resolveRef + SpySessionResolution+Switch ▶ Infrastructure.History.read ▶ Compute.History.parseConversation ▶ buffer.write(SpyState.preview + selectedID)`
///
/// The dispatch payload carries only the session *id* (all Presentation knows);
/// the resolve is a single head stage: it reads the spy pane's current scope
/// directly (`kernel.buffer.read`), calls the lookup, and the shared Switch
/// (`SpySessionResolution+Switch.swift`) translates the Optional onto verbs,
/// keyed off the captured `payload.id` (identity travels as a parameter) —
/// refs never enter the buffer, so this is the one place id → path happens.
/// `sweepsAll: true`: the cross-catalog search sweeps `.all`, so a hit can
/// name a session outside the spy's current `.project` scope (ids are UUIDs,
/// unambiguous root-wide — the port doc carries the full reasoning). A gone
/// session `.fail`s into the error sink (`SessionNotFoundError`).

/// The pipeline as a value — the payload is captured (its `id` both enters the
/// pipe and lands in `SpyState.selectedID` at the end).
package func selectSpySessionPipe(_ payload: SelectSessionPayload) -> Pipe<SelectSessionPayload, [Turn]> {
    pipeline(note: "read the spy pane's current scope — assemble the resolveRef payload (sweeping .all on a miss)") {
        (kernel: Kernel, _: SelectSessionPayload) -> Verb<ResolveHistoryRefPayload> in
        let scope = await kernel.buffer.read(SpyState.self).scope
        return .next(ResolveHistoryRefPayload(id: payload.id, scope: scope, sweepsAll: true))
    }
    .pipe(Callable.Infrastructure.History.resolveRef)   // ResolveHistoryRefPayload -> SessionFileRef?
    .pipe(note: "Switch: resolve id -> file ref (SpySessionResolution+Switch)") {
        (_: Kernel, ref: SessionFileRef?) -> Verb<SessionFileRef> in
        spySessionResolutionSwitch(id: payload.id, ref: ref)
    }
    .pipe(Callable.Infrastructure.History.read)              // SessionFileRef -> SessionRaw?
    .pipe(note: "Switch: not-found is fatal here (historyReadMissSwitch; ref.id == payload.id by construction — resolveRef matched on exactly that id)") {
        (_: Kernel, raw: SessionRaw?) -> Verb<SessionRaw> in
        historyReadMissSwitch(id: payload.id, raw: raw)
    }
    .pipe(Callable.Compute.History.parseConversation)        // SessionRaw -> [Turn]
    .map(note: "preview = the tail window only (ConversationWindow.size) — a long session must not park its whole conversation in SpyState") {
        Array($0.suffix(ConversationWindow.size))
    }
    .effect(note: "publish SpyState.preview + selectedID") { kernel, turns in
        await kernel.buffer.mutate(SpyState.self) {
            $0.selectedID = payload.id
            $0.preview = turns
        }
    }
    .seal()
}

/// Executor: no pre-pipe state — selection is fully published by the pipe.
package func selectSpySession(_ kernel: Kernel, _ payload: SelectSessionPayload) async throws {
    try await kernel.run(selectSpySessionPipe(payload), payload)
}
