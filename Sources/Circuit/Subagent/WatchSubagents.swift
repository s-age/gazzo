// Scoped import — deliberately NOT `import Foundation`: Foundation declares
// its own (non-generic) `Pipe` class, which collides with `Pipe<I, O>`
// (the pipeline type every factory below returns) the moment a whole-module
// `import Foundation` puts both `Pipe` names in unqualified scope. Only
// `Data` is needed here (the raw meta.json bytes flowing through the
// guarded-read stage), so import exactly that declaration.
import struct Foundation.Data
import Kernel
import Contract

/// Pipeline: `effect(lastExit=nil) ▶ Infrastructure.Subagent.watchSubagents ▶ map(SubagentWatchCursor) ▶ Bridge (divert → reloadSubagentsPipe)`
///
/// The subagent-detection watch's own entry, `Circuit.Subagent.watchSubagents` —
/// long-running like the session file watch and the agent stream loop:
/// `SessionsViewModel` `dispatch`es it from a
/// per-session `Task` and observes completion via `SubagentsState.lastExit[id]`
/// (a snapshot-then-wait-for-change, `awaitSubagentWatchSettled` — never
/// `kernel.call`, which is test-only now); `SubagentCircuit.watchSubagents`
/// itself fire-and-forgets this pipe into a detached `Task` (see that
/// method's doc comment in `Sources/Circuit/Circuit.swift`), so the serial
/// `CommandBus` is never parked for the watch's whole lifetime.
///
/// **The initial reload is NOT special-cased here** — arming diverts
/// straight into `reloadSubagentsPipe`, the SAME pipe the loop's
/// `.entriesChanged` branch re-enters on every later signal.
/// `Infrastructure.Subagent.watchSubagents` opens its kqueue BEFORE
/// returning (watch-then-list ordering, arch'd into the port itself), so
/// nothing that appears between arm and the first reload pass is missed.
///
/// The `lastExit=nil` effect mirrors `watchSessionPipe`'s own head: a throw
/// below (`Infrastructure.Subagent.watchSubagents` failing to resolve the
/// session — the brand-new-tab race a session's tab opens optimistically
/// before Claude Code has written its native jsonl, the same window
/// `Circuit.Sessions.watchSession`'s own preflight handles for the session
/// file watch) leaves `SubagentsState.lastExit[id]` `nil`, letting the
/// executor's `catch` (below) write `.failed` and
/// `SessionsViewModel.subagentWatchDidFinish`'s fallback read it — the
/// busy-loop gate this pair closes (a failed watch must NOT be immediately
/// re-armed by the reconciler on every reconcile tick).
package func watchSubagentsPipe(_ id: SessionID) -> Pipe<SessionID, Void> {
    pipeline(note: "head: the session id enters (SessionsViewModel's per-session watch Task)") {
        (_: Kernel, id: SessionID) -> Verb<SessionID> in
        .next(id)
    }
    .effect(note: "clear the previous exit reason (a throw below leaves it nil, letting subagentWatchDidFinish's fallback settle .failed) and bump the attempt generation (kernel.call elimination's race-free completion signal — SessionsViewModel.awaitSubagentWatchSettled's doc) — same atomic mutate, so a Task-side observer that misses the transient lastExit=nil can never miss the generation bump") { kernel, id in
        await kernel.buffer.mutate(SubagentsState.self) {
            $0.lastExit[id] = nil
            $0.generation[id, default: 0] += 1
        }
    }
    .pipe(Callable.Infrastructure.Subagent.watchSubagents)   // SessionID -> SubagentWatchHandle
    .map(note: "→ SubagentWatchCursor (handle + session id — identity travels as a parameter)") {
        SubagentWatchCursor(id: id, handle: $0)
    }
    .pipe(note: "Bridge: enter the shared reload pipe — its own tail re-arms the loop, so this IS the initial pass",
          divertsTo: ["Circuit.Subagent.reload"]) {
        (_: Kernel, cursor: SubagentWatchCursor) -> Verb<Void> in
        .divert(Diversion(reloadSubagentsPipe(cursor), cursor))
    }
    .seal()
}

/// Pipeline: `buffer.read(SubagentsState.bySession[id]) ▶ Infrastructure.Subagent.listSubagents ▶ Compute.Subagent.diffSubagents ▶ divert(decodeAndPublishSubagentsPipe, built from the just-diffed refs)`
///
/// The reload — shared verbatim by the arm pipe above (once) and
/// `subagentWatchLoopPipe`'s `.entriesChanged` branch (every later signal):
/// list the current `subagents/` entries, diff against what
/// `SubagentsState` already knows, and hand the new-only refs to
/// `decodeAndPublishSubagentsPipe` for the per-file fan-out.
///
/// **Why this diverts into a pipe built from the diffed refs, rather than
/// chaining a `fork` inline:** a `fork`'s branch array is fixed at PIPE-VALUE
/// construction time (`fetchSpySessionsPipe(fileCount:)`'s "the executor
/// builds the branch array from the list result at run time" idiom), but
/// this reload runs entirely inside an already-running `kernel.run`/
/// `.divert` chain — there is no executor boundary here to pre-size a fork
/// from. Building `decodeAndPublishSubagentsPipe(cursor:refs:)` from the
/// refs this stage just computed, THEN diverting into it, is the mechanical
/// equivalent of that idiom applied to a mid-loop stage instead of an
/// executor: `Diversion` is plain data, so constructing its target pipe
/// with a just-computed parameter is exactly as legitimate as constructing
/// it with a captured cursor (`streamLoopPipe`'s self-divert precedent) —
/// the array simply rides as a Swift closure capture instead of a Contract
/// DTO field.
package func reloadSubagentsPipe(_ cursor: SubagentWatchCursor) -> Pipe<SubagentWatchCursor, Void> {
    pipeline(note: "head: read SubagentsState.bySession[cursor.id] directly (buffer read, not a symbol call) — carries `known` alongside the cursor for the listing stage below") {
        (kernel: Kernel, cursor: SubagentWatchCursor) -> Verb<(SubagentWatchCursor, [SubagentMeta])> in
        let known = await kernel.buffer.read(SubagentsState.self).bySession[cursor.id] ?? []
        return .next((cursor, known))
    }
    .fork(
        pipeline(note: "b1: keep (cursor, known) as-is") {
            (_: Kernel, pair: (SubagentWatchCursor, [SubagentMeta])) -> Verb<(SubagentWatchCursor, [SubagentMeta])> in
            .next(pair)
        }.seal(),
        pipeline(note: "b2: list the current subagents/ entries") {
            (_: Kernel, pair: (SubagentWatchCursor, [SubagentMeta])) -> Verb<(SubagentWatchCursor, [SubagentMeta])> in
            .next(pair)
        }
        .map(note: "project the session id") { $0.0.id }
        .pipe(Callable.Infrastructure.Subagent.listSubagents)
        .seal(),
        note: "A,B — listSubagents runs on the session id while (cursor, known) flows on; joined as a flat tuple, flattened below"
    )
    .map(note: "flatten the fork join into (cursor, known, entries)") { joined in
        (joined.0.0, joined.0.1, joined.1)
    }
    .map(note: "project the diffSubagents payload (known meta + freshly listed entries)") { triple in
        DiffSubagentsPayload(known: triple.1, entries: triple.2)
    }
    .pipe(Callable.Compute.Subagent.diffSubagents)   // DiffSubagentsPayload -> [SubagentFileRef]
    .pipe(note: "divert into decodeAndPublishSubagentsPipe, built from the just-diffed new-only refs — the refs ride as a Swift closure capture, alongside the outer `cursor` param (the streamLoopPipe self-divert precedent applied to a mid-loop stage instead of an executor)",
          divertsTo: ["Circuit.Subagent.decodeAndPublish"]) {
        (_: Kernel, newRefs: [SubagentFileRef]) -> Verb<Void> in
        .divert(Diversion(decodeAndPublishSubagentsPipe(cursor: cursor, refs: newRefs), ()))
    }
    .seal()
}

/// Pipeline: `fork([readSubagentMeta ▶ decodeMeta] ×N, swallowing per-file errors) ▶ compactMap ▶ effect(fetch parentIsStreaming + place via SubagentsState.addDetected) ▶ divert(subagentWatchLoopPipe) — re-arm on success too`
///
/// The per-file fan-out — `fetchSpySessionsPipe`'s `fork([Pipe])` shape
/// applied to newly-diffed subagent refs. Each branch captures its OWN
/// `ref` directly (no index-based re-picking against an in-pipe listing is
/// needed here, unlike `pickListedFileStage`: `refs` is already the exact,
/// just-computed new-only set — nothing can have shrunk between the diff and
/// this fork, since both run in the same uninterrupted stage chain).
/// `Infrastructure.Subagent.readSubagentMeta`'s contract is a plain `Data?`
/// rather than a throwing `SubagentMetaNotFoundError` — the handler catches the
/// vanished-file case itself, so a branch's own Switch just diverts a `nil`
/// to `.abort(nil)` (`searchCatalogPipe`'s "one bad file must not kill the
/// sweep" precedent, expressed here as a value+switch);
/// `Compute.Subagent.decodeMeta`'s own `nil` (malformed JSON) flows
/// through as a plain `.next(nil)` — both origins are indistinguishable to
/// the final `compactMap`, which is exactly the point.
///
/// The trailing effect is fetch (`ConversationState.status[id]`, the flowing
/// `decoded` array) + place (`SubagentsState.addDetected`) only — no
/// composition lives here, matching arch-circuit's effect budget. The tail
/// divert into `subagentWatchLoopPipe` is what makes THIS pipe (not a
/// separate reload-then-rearm pipe) the loop's re-arm point: both the arm
/// pipe's initial pass and every `.entriesChanged` re-arm converge here and
/// leave through the SAME re-arm stage.
package func decodeAndPublishSubagentsPipe(cursor: SubagentWatchCursor, refs: [SubagentFileRef]) -> Pipe<Void, Void> {
    let branches: [Pipe<Void, SubagentMeta?>] = refs.map { ref in
        pipeline(note: "b: this new subagent's ref (captured — the exact just-diffed value, not re-derived from the flowing value)") {
            (_: Kernel, _: Void) -> Verb<SubagentFileRef> in
            .next(ref)
        }
        .pipe(Callable.Infrastructure.Subagent.readSubagentMeta)   // SubagentFileRef -> Data?
        .pipe(note: "Switch: a vanished/unreadable meta.json (nil, contract reshaped) diverts to a skip so one bad file can't kill the reload") {
            (_: Kernel, data: Data?) -> Verb<Data> in
            guard let data else {
                return .abort(SubagentMeta?.none as Any)
            }
            return .next(data)
        }
        .map(note: "build the decodeMeta payload (ref + parent session id captured from the outer scope)") { data in
            DecodeSubagentMetaPayload(ref: ref, data: data, parentSessionID: cursor.id)
        }
        .pipe(Callable.Compute.Subagent.decodeMeta)
        .seal()
    }
    return pipeline(note: "head: enters the decode+publish pipe (built per-invocation from the just-diffed new refs)") {
        (_: Kernel, _: Void) -> Verb<Void> in
        .next(())
    }
    .fork(branches, arity: .runtime, note: "decode each new subagent's meta.json in parallel; per-file errors are swallowed")
    .map(note: "drop nils (swallowed read failures + genuine decode failures alike)") { $0.compactMap { $0 } }
    .effect(note: "fetch ConversationState.status[cursor.id] (buffer read) + place via SubagentsState.addDetected — fetch+place only, skipped entirely when nothing new survived") { kernel, decoded in
        guard !decoded.isEmpty else { return }
        let parentIsStreaming = await kernel.buffer.read(ConversationState.self).status[cursor.id] == .streaming
        await kernel.buffer.mutate(SubagentsState.self) {
            $0.addDetected(decoded, parentIsStreaming: parentIsStreaming)
        }
    }
    .pipe(note: "re-arm: a successful reload ALSO re-arms the watch loop", divertsTo: ["Circuit.Subagent.watchLoop"]) {
        (_: Kernel, _: [SubagentMeta]) -> Verb<Void> in
        .divert(Diversion(subagentWatchLoopPipe(cursor), cursor))
    }
    .seal()
}

/// Pipeline: `Infrastructure.Subagent.nextSubagentChange ▶ Switch(.entriesChanged → divert(reloadSubagentsPipe) | .vanished → divert(cleanup) | .stopped → abort)`
///
/// The self-divert loop behind subagent detection — the `Circuit/Sessions/WatchLoop.swift`
/// shape applied to a staged directory-watch signal. `watchSubagentsPipe`
/// enters it (via `reloadSubagentsPipe`'s tail) once; every re-arm (another
/// successful reload) diverts straight back in. The framework guarantees a
/// self-divert is an iteration, not a recursion (O(1) stack) — never rewrite
/// this as a recursive call.
package func subagentWatchLoopPipe(_ cursor: SubagentWatchCursor) -> Pipe<SubagentWatchCursor, Void> {
    pipeline(note: "project the watch handle — the Switch below still builds its Diversions from the captured cursor, not this stage's own flowing value") {
        (_: Kernel, cursor: SubagentWatchCursor) -> Verb<SubagentWatchHandle> in
        .next(cursor.handle)
    }
    .pipe(Callable.Infrastructure.Subagent.nextSubagentChange)   // SubagentWatchHandle -> SubagentWatchSignal
    .pipe(note: "Switch: .entriesChanged re-arms via reloadSubagentsPipe (fired uniformly whether the change was new subagents/ content or a deeper level's first appearance); .vanished detours into cleanup; .stopped ends the loop (unwatchSubagents/cancellation already released the watcher)",
          divertsTo: ["Circuit.Subagent.reload", "Circuit.Subagent.cleanup"]) {
        (_: Kernel, signal: SubagentWatchSignal) -> Verb<Void> in
        switch signal {
        case .entriesChanged:
            return .divert(Diversion(reloadSubagentsPipe(cursor), cursor))
        case .vanished:
            return .divert(Diversion(subagentCleanupWatchPipe(cursor), cursor))
        case .stopped:
            return .abort(())
        }
    }
    .seal()
}

/// Pipeline: `effect(SubagentsState.lastExit=.vanished) ▶ tap(Infrastructure.Subagent.unwatchSubagents) ▶ abort`
///
/// The loop's `.vanished` divert target — the currently-watched level's own
/// directory disappeared. Settles the exit reason BEFORE releasing the
/// watcher's resources (mirrors `cleanupWatchPipe`'s ordering — settle
/// intent, then tear down), then ends: no re-arm at any stage (mirrors
/// `cleanupWatchPipe`'s "no step-down" discipline, applied here across the 3
/// staged levels instead of one file).
package func subagentCleanupWatchPipe(_ cursor: SubagentWatchCursor) -> Pipe<SubagentWatchCursor, Void> {
    pipeline(note: "head: the cursor enters (subagentWatchLoopPipe's .vanished divert)") {
        (_: Kernel, cursor: SubagentWatchCursor) -> Verb<SubagentWatchCursor> in
        .next(cursor)
    }
    .effect(note: "SubagentsState.lastExit=.vanished — before the tap releases the watcher") { kernel, cursor in
        await kernel.buffer.mutate(SubagentsState.self) {
            $0.lastExit[cursor.id] = .vanished
        }
    }
    .map(note: "project the handle — nothing downstream needs the rest of the cursor") { $0.handle }
    .pipe(Callable.Infrastructure.Subagent.unwatchSubagents)     // release the watcher's resources (idempotent)
    .pipe(note: "vanished-exit — ends here, no re-arm") {
        (_: Kernel, _: Void) -> Verb<Void> in
        .abort(())
    }
    .seal()
}

/// Executor: the pipe publishes the normal-flow exit reason itself
/// (`.vanished`, via `subagentCleanupWatchPipe`); this `catch` is what
/// settles `.failed` for everything else that can end the loop WITHOUT ever
/// reaching that pipe — most notably `Infrastructure.Subagent.watchSubagents`
/// throwing `SessionNotFoundError` in the brand-new-session race (see
/// `watchSubagentsPipe`'s doc). Cancellation (quit teardown) is excluded:
/// `nextSubagentChange` resolves a cancelled wait as `.stopped` (a NORMAL
/// return, per `SubagentDirectoryWatcher`'s `withTaskCancellationHandler`),
/// so `kernel.run` returns without throwing and this `catch` never even
/// fires for that path — the guard below is a defensive belt-and-suspenders
/// for the unlikely case that assumption ever changes.
package func watchManagedSubagents(_ kernel: Kernel, _ id: SessionID) async throws {
    do {
        try await kernel.run(watchSubagentsPipe(id), id)
    } catch {
        if !(error is CancellationError) {
            await kernel.buffer.mutate(SubagentsState.self) {
                $0.lastExit[id] = .failed
            }
        }
        throw error
    }
}
