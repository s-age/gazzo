import Kernel
import Contract

/// Pipeline: `pipe input = the next page's SessionFileRefs (sliced off SpyState.remainingRefs by the executor) ▶ fork([pickListedFileStage ▶ read ▶ summarize] ×N) ▶ compactMap ▶ buffer.write(SpyState.applyNextPage)`
///
/// The infinite scroll's page-in: the catalog list's bottom sentinel
/// dispatches this when it scrolls into view. Unlike `fetchSpySessions`, this
/// pipeline never calls `Infrastructure.History.list` itself — the listing
/// already happened once, at the initial fetch, and its stat-only tail lives
/// in `SpyState.remainingRefs` (the `ConversationState.older` precedent: an
/// index resolved once, paged from thereafter). The executor slices the next
/// `SpyCatalog.pageSize` refs off that tail and feeds them straight in as the
/// pipe's own input, reusing the exact same per-file fan-out
/// (`pickListedFileStage ▶ read ▶ summarize`) `fetchSpySessionsPipe` uses.
///
/// No re-sort on the way out: the slice was already a contiguous newest-first
/// span of `remainingRefs`, and `fork`'s array overload preserves branch
/// order — only a vanished file (an `.abort(nil)` branch) needs dropping.

// MARK: - The pipe

/// The pipeline as a value. `fileCount` fixes the fan-out arity — the
/// executor sizes it from `SpyState.remainingRefs.count`, capped at
/// `SpyCatalog.pageSize`.
package func loadMoreSpySessionsPipe(fileCount: Int) -> Pipe<[SessionFileRef], [SessionSummary]> {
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
    return pipeline(note: "identity — the page already arrived as this pipe's own input") {
        (_: Kernel, refs: [SessionFileRef]) -> Verb<[SessionFileRef]> in
        .next(refs)
    }
    .fork(branches, arity: .runtime, note: "read + summarize each session file in parallel")
    .map(note: "drop vanished branches — already newest-first, no re-sort needed") {
        $0.compactMap { $0 }
    }
    .effect(note: "append the page (SpyState.applyNextPage); shrink remainingRefs by what this page consumed") { kernel, page in
        await kernel.buffer.mutate(SpyState.self) {
            $0.applyNextPage(page, consumed: fileCount)
        }
    }
    .seal()
}

/// Executor: read the buffer directly to guard (a page already in flight, or
/// nothing left) and slice the next page — mechanical bounds/emptiness
/// checks, the same tier as `pickListedFileStage`'s own guard, not a decision
/// that belongs in Compute. Skips silently: the sentinel fires on
/// appearance, so a no-op must never raise a banner.
package func loadMoreSpySessions(_ kernel: Kernel, _ payload: LoadMoreSpySessionsPayload) async throws {
    let state = await kernel.buffer.read(SpyState.self)
    guard !state.isLoadingMore, !state.remainingRefs.isEmpty else { return }
    let page = Array(state.remainingRefs.prefix(SpyCatalog.pageSize))
    await kernel.buffer.mutate(SpyState.self) { $0.isLoadingMore = true }
    do {
        try await kernel.run(loadMoreSpySessionsPipe(fileCount: page.count), page)
    } catch {
        await kernel.buffer.mutate(SpyState.self) { $0.isLoadingMore = false }
        throw error
    }
}
