import Kernel
import Contract

/// Pipeline: `Infrastructure.History.list ▶ sort + split (this page, remaining tail) ▶ fork(b1: [pickListedFileStage ▶ read ▶ summarize] ×N ▶ Emitter, b2: keep the tail) ▶ buffer.write(SpyState.summaries + .remainingRefs)`
///
/// gazzo's `fork` showcase: the per-file fan-out uses the homogeneous array
/// overload, and the branch array is built **per invocation** (pipe-as-value) —
/// the executor sizes it with a lightweight (stat-only) sizing `list` call,
/// while each branch picks its file from the *in-pipe* listing via the shared
/// `pickListedFileStage` prefix, so a listing that changed between the two
/// calls degrades gracefully: a vanished slot `.abort(nil)`s and the post-fork
/// Emitter (`FetchSpySessionsPipe+Emitter.swift`) compact-maps it away.
///
/// Both the executor's sizing call and the pipe's own listing apply the
/// identical newest-first-then-page-size split (stat-only — `list` never
/// reads a file's contents), so the fork arity and the in-pipe listing agree.
/// The tail past this first page still matters once the pipe is past the
/// per-file fork — `SpyState.remainingRefs` is what the infinite scroll's
/// `loadMoreSessions` pages in from — so a second `fork` (A ⇒ B,C: b1
/// summarizes this page, b2 passes the tail through untouched) joins them as
/// a flat `(summaries, tail)` pair, the same shape `loadOlderTurnsPipe` uses
/// to carry a page's identity past its own byte-range read.

// MARK: - Shared pick stage (canonical owner: the fetch fan-out)

/// The fork branches' shared prefix — "pick listed file #`index` from the
/// *in-pipe* listing, `.abort(nil)` if the listing shrank" — used verbatim by
/// the fetch and search sweeps (`searchCatalogPipe`); only the vanished
/// value's type differs (`R?.none` must match the branch's join type, or the
/// fork's collect cast would trap — hence the `vanishing:` type witness,
/// which is also why `R` cannot simply be inferred). A builder-returning
/// *prefix factory*, not a part file: `PipeBuilder` has no pipe-value
/// concatenation, so each owner appends its own stages and seals — there is
/// no standalone pipe here to describe.
package func pickListedFileStage<R: Sendable>(
    _ index: Int, vanishing: R.Type
) -> PipeBuilder<[SessionFileRef], SessionFileRef> {
    pipeline(note: "pick listed file #\(index) (abort nil if the listing shrank)") {
        (_: Kernel, refs: [SessionFileRef]) -> Verb<SessionFileRef> in
        refs.indices.contains(index) ? .next(refs[index]) : .abort(R?.none as Any)
    }
}

// MARK: - The pipe

/// The pipe's own entry: `fetchSpySessions`'s executor just forward-drives
/// this — there is no pre-pipe sizing call. `Infrastructure.History.list`
/// runs exactly once: its result both sizes the fan-out AND is the in-pipe
/// listing the fork reads from.
package func fetchSpySessionsPipe(_ scope: HistoryScope) -> Pipe<HistoryScope, Void> {
    pipeline(Callable.Infrastructure.History.list)   // HistoryScope -> [SessionFileRef]
        .map(note: "sort newest-first, split into this page (SpyCatalog.pageSize) and the remaining tail — stat-only, no content read yet") {
            let sorted = $0.sorted(by: SessionFileRef.byModifiedDesc)
            return (Array(sorted.prefix(SpyCatalog.pageSize)), Array(sorted.dropFirst(SpyCatalog.pageSize)))
        }
        .pipe(note: "size the fan-out from this page's count, then divert into fetchSpySessionsPagePipe built with that exact count (the decodeAndPublishSubagentsPipe sizing-call idiom, applied to what was the executor's own pre-pipe sizing call)",
              divertsTo: ["Circuit.Spy.fetchSessionsPage"]) {
            (_: Kernel, pair: ([SessionFileRef], [SessionFileRef])) -> Verb<Void> in
            .divert(Diversion(fetchSpySessionsPagePipe(fileCount: pair.0.count), pair))
        }
        .seal()
}

/// The pipeline as a value — split from execution so it can be introspected
/// without running. Not a dispatch endpoint — `fetchSpySessionsPipe`'s own
/// divert target, built fresh per fetch from the just-listed (page, tail)
/// split. `fileCount` fixes the fan-out arity (this page's size, i.e.
/// `page.count`); everything else flows.
package func fetchSpySessionsPagePipe(fileCount: Int) -> Pipe<([SessionFileRef], [SessionFileRef]), ([SessionSummary], [SessionFileRef])> {
    let branches: [Pipe<[SessionFileRef], SessionSummary?>] = (0..<fileCount).map { index in
        pickListedFileStage(index, vanishing: SessionSummary.self)
            .fork(
                pipeline(note: "A: keep the ref as-is") {
                    (_: Kernel, ref: SessionFileRef) -> Verb<SessionFileRef> in
                    .next(ref)
                }.seal(),
                pipeline(note: "B: read this file") {
                    (_: Kernel, ref: SessionFileRef) -> Verb<SessionFileRef> in
                    .next(ref)
                }
                .pipe(Callable.Infrastructure.History.read)   // SessionFileRef -> SessionRaw?
                .seal(),
                note: "A,B — the ref flows on (needed for the Switch's error) while the read happens alongside"
            )
            .pipe(note: "Switch: not-found is fatal here (historyReadMissSwitch; a vanished file mid-read still fails the whole page, unlike pickListedFileStage's own soft shrink-abort above)") {
                (_: Kernel, joined: (SessionFileRef, SessionRaw?)) -> Verb<SessionRaw> in
                historyReadMissSwitch(id: joined.0.id, raw: joined.1)
            }
            .pipe(Callable.Compute.History.summarize)           // SessionRaw -> SessionSummary
            .map(note: "lift to Optional so an aborted branch joins as nil") { Optional($0) }
            .seal()
    }
    return pipeline(note: "head: (this page's refs, remaining tail) enters — fetchSpySessionsPipe's own divert target, sized exactly to the page's count") {
        (_: Kernel, pair: ([SessionFileRef], [SessionFileRef])) -> Verb<([SessionFileRef], [SessionFileRef])> in
        .next(pair)
    }
    .fork(
        pipeline(note: "b1: this page's refs") {
            (_: Kernel, pair: ([SessionFileRef], [SessionFileRef])) -> Verb<[SessionFileRef]> in
            .next(pair.0)
        }
        .fork(branches, arity: .runtime, note: "read + summarize each session file in parallel")
        .map(note: "Emitter: drop vanished branches; sort byModifiedDesc (FetchSpySessionsPipe+Emitter)",
             fetchSpySessionsEmit)
        .seal(),
        pipeline(note: "b2: the remaining tail, untouched") {
            (_: Kernel, pair: ([SessionFileRef], [SessionFileRef])) -> Verb<[SessionFileRef]> in
            .next(pair.1)
        }.seal(),
        note: "A ⇒ B,C — this page is read+summarized while the remaining tail passes through; joined as (summaries, tail)"
    )
    .effect(note: "replace SpyState.summaries + .remainingRefs; clear isLoading") { kernel, pair in
        await kernel.buffer.mutate(SpyState.self) {
            $0.summaries = pair.0
            $0.remainingRefs = pair.1
            $0.isLoading = false
        }
    }
    .seal()
}

/// Executor: publish the requested scope + loading flag (pre-pipe), then
/// forward-drive the pipe — the sizing list call the pipe itself makes as
/// its own head stage. The `catch` clears the loading flag the pipe's
/// `.effect` never reached — the error itself surfaces via the dispatch error
/// sink (global banner).
package func fetchSpySessions(_ kernel: Kernel, _ payload: FetchSessionsPayload) async throws {
    await kernel.buffer.mutate(SpyState.self) {
        $0.scope = payload.scope
        $0.isLoading = true
    }
    do {
        try await kernel.run(fetchSpySessionsPipe(payload.scope), payload.scope)
    } catch {
        await kernel.buffer.mutate(SpyState.self) { $0.isLoading = false }
        throw error
    }
}
