import Kernel
import Contract

/// Pipeline: `Infrastructure.History.list ▶ divert(searchCatalogMatchPipe, sized from the just-listed refs) ▶ fork([pick #i ▶ read ▶ Compute.History.match] ×N, swallowing read errors) ▶ compactMap ▶ buffer.read(SessionsState) + Compute.Search.mergeCatalogHits ▶ buffer.write(SearchState)`
///
/// One query sweeps **both** catalogs — the
/// native jsonl content of every session under the history root (`.all`,
/// never scope-narrowed: managed sessions' conversations are native files
/// too, so one content sweep covers both) and, in the merge (a single stage
/// reads `SessionsState` directly via `kernel.buffer.read`, then
/// `Compute.Search.mergeCatalogHits` joins), the managed records' `name`s so
/// a managed session whose name matches surfaces even when its conversation
/// doesn't.
///
/// **The sizing list call lives in the pipe**, not ahead of it in the
/// executor: `searchCatalogPipe`
/// itself calls `Infrastructure.History.list`, then sizes + builds
/// `searchCatalogMatchPipe(fileCount:query:)` from the just-listed refs and
/// diverts into it — `decodeAndPublishSubagentsPipe`'s "a fork's branch array
/// is fixed at pipe-VALUE construction time, so build the pipe from a
/// just-computed count, then divert into it" idiom, applied to the pipe's
/// own sizing call. `searchCatalogMatchPipe`
/// reuses the fetch/search sizing-call idiom verbatim (each branch enters via
/// the shared `pickListedFileStage` prefix — canonical owner
/// `Spy/FetchSessions.swift` — `.abort(nil)`-ing a slot the listing shrank out
/// from under), and each branch's second stage swallows a read error into
/// `.abort(nil)` — one bad file must not kill the sweep (arch-circuit's
/// search rule, carried over).

/// The pipe's own entry: `searchCatalog`'s
/// executor just forward-drives this. `query` is captured into
/// `searchCatalogMatchPipe`.
package func searchCatalogPipe(query: String) -> Pipe<Void, [CatalogSearchHit]> {
    pipeline(note: "head: Void enters — the sweep is always .all (never scope-narrowed)") {
        (_: Kernel, _: Void) -> Verb<HistoryScope> in
        .next(.all)
    }
    .pipe(Callable.Infrastructure.History.list)   // HistoryScope -> [SessionFileRef]
    .pipe(note: "size the fan-out from the just-listed refs, then divert into searchCatalogMatchPipe built with that exact count (the decodeAndPublishSubagentsPipe sizing-call idiom, applied to what was the executor's own pre-pipe call)",
          divertsTo: ["Circuit.Search.catalogMatch"]) {
        (_: Kernel, refs: [SessionFileRef]) -> Verb<[CatalogSearchHit]> in
        .divert(Diversion(searchCatalogMatchPipe(fileCount: refs.count, query: query), refs))
    }
    .seal()
}

/// The pipeline as a value — split from execution so it can be introspected
/// without running. Not a dispatch endpoint — `searchCatalogPipe`'s own
/// divert target, built fresh per search from the just-listed refs.
/// `fileCount` fixes the fan-out arity (must equal the refs array's own
/// count — the divert hands both together); `query` is captured into every
/// branch, the merge stage and the final `.effect`.
package func searchCatalogMatchPipe(fileCount: Int, query: String) -> Pipe<[SessionFileRef], [CatalogSearchHit]> {
    let branches: [Pipe<[SessionFileRef], SearchHit?>] = (0..<fileCount).map { index in
        pickListedFileStage(index, vanishing: SearchHit.self)
        // Infrastructure.History.read's own contract returns SessionRaw?
        // for every caller (miss severity is a fact of the calling context,
        // not the port) — a plain .pipe(read) flows the Optional instead of
        // throwing, so the swallow is a value + Switch instead of a caught
        // throw. One bad file must not kill the sweep (arch-circuit's search
        // rule).
        .pipe(Callable.Infrastructure.History.read)   // SessionFileRef -> SessionRaw?
        .pipe(note: "Switch: a vanished/unreadable file (nil) swallows to a skip so one bad file can't kill the sweep") {
            (_: Kernel, raw: SessionRaw?) -> Verb<SessionRaw> in
            guard let raw else {
                return .abort(SearchHit?.none as Any)
            }
            return .next(raw)
        }
        .map(note: "build the match payload (the captured query folds in)") { raw in
            MatchComputePayload(raw: raw, query: query)
        }
        .pipe(Callable.Compute.History.match)                    // -> SearchHit?
        .seal()
    }
    return pipeline(note: "head: the just-listed refs enter (searchCatalogPipe's own divert target, sized exactly to fileCount)") {
        (_: Kernel, refs: [SessionFileRef]) -> Verb<[SessionFileRef]> in
        .next(refs)
    }
    .fork(branches, arity: .runtime, note: "read + match each session file in parallel; per-file errors are swallowed")
    .map(note: "drop non-matches") { hits in
        hits.compactMap { $0 }
    }
    .pipe(note: "buffer.read(SessionsState) — assemble the mergeCatalogHits payload (the captured query folds in)") {
        (kernel: Kernel, content: [SearchHit]) -> Verb<MergeCatalogHitsComputePayload> in
        let managed = await kernel.buffer.read(SessionsState.self)
        return .next(MergeCatalogHitsComputePayload(content: content, managed: managed.sessions, query: query))
    }
    .pipe(Callable.Compute.Search.mergeCatalogHits)   // MergeCatalogHitsComputePayload -> [CatalogSearchHit]
    .effect(note: "publish SearchState.hits + query; clear isSearching") { kernel, merged in
        await kernel.buffer.mutate(SearchState.self) { $0.publish(hits: merged, query: query) }
    }
    .seal()
}

/// Executor: raise `SearchState.isSearching` (the sidebar overlay's signal),
/// then forward-drive the pipe — the sizing list call the pipe itself
/// makes as its own head stage. The pipe's final effect clears the flag on
/// the success path; the `catch` clears it on *every* throw (the pipe's own
/// sizing call included, and any non-swallowed downstream failure) before
/// re-rethrowing to the dispatch error sink — a failed search must never
/// strand the overlay on screen.
package func searchCatalog(_ kernel: Kernel, _ payload: SearchCatalogPayload) async throws {
    await kernel.buffer.mutate(SearchState.self) { $0.beginSearch(query: payload.query) }
    do {
        try await kernel.run(searchCatalogPipe(query: payload.query), ())
    } catch {
        await kernel.buffer.mutate(SearchState.self) { $0.isSearching = false }
        throw error
    }
}
