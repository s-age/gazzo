import Kernel
import Contract

/// Pipeline: `id head ▶ buffer.read(ConversationState) + Compute.Sessions.olderPage + OlderPage+Switch (nil → abort) ▶ effect(claim isLoadingOlder) ▶ fork(keep-page, Infrastructure.History.readSlices) ▶ Compute.History.parseTurnSlices (→ OlderTurnsParsed) ▶ buffer.write(ConversationState.applyOlderPage)`
///
/// The infinite scroll's page-in: the conversation view's top
/// sentinel dispatches this when it scrolls into view; the pipeline takes the
/// newest `ConversationWindow.size` slices off the session's `older` index,
/// reads exactly those byte ranges back, re-materializes them through the
/// same decoding path the digest used, and prepends them to the window.
///
/// Skips silently (`.abort`) when a page is already in flight, no older
/// turns remain, or the session was never digested — the head stage reads
/// the buffer state directly (`kernel.buffer.read`) and calls
/// `Compute.Sessions.olderPage`, which resolves the page or decides the skip;
/// the pure `OlderPage+Switch` only translates `nil` onto `.abort` (the
/// sentinel fires on appearance, so a no-op dispatch must never raise a
/// banner). Dispatches are serialized on the CommandBus, so the guard-then-
/// claim across two stages cannot interleave with a second `loadOlderTurns`.
/// The slice read is A ⇒ B,C — the page's `sessionID` and `slices` are still
/// needed once the lines are back — so a `fork` (b1: keep-page pass-through,
/// b2: the `readSlices` call) joins them as a flat `(page, lines)` pair;
/// `parseTurnSlices` returns the session-keyed `OlderTurnsParsed` carrier
/// directly (the `decodeToolDetail` precedent) — no hand-written pairing
/// stage remains.
///
/// A `StaleHistoryIndexError` from `readSlices` (the file shrank — rewritten,
/// offsets void) is caught by the executor, which clears the in-flight flag
/// and re-digests the whole file instead of failing.

// MARK: - The pipe

package func loadOlderTurnsPipe(_ payload: LoadOlderTurnsPayload) -> Pipe<LoadOlderTurnsPayload, OlderTurnsParsed> {
    pipeline(note: "read the in-flight flag, older index and indexed ref — assemble the olderPage payload") {
        (kernel: Kernel, _: LoadOlderTurnsPayload) -> Verb<OlderPageComputePayload> in
        let state = await kernel.buffer.read(ConversationState.self)
        return .next(OlderPageComputePayload(
            id: payload.id,
            isLoading: state.isLoadingOlder.contains(payload.id),
            indexed: state.indexedRef[payload.id],
            older: state.older[payload.id] ?? []
        ))
    }
    .pipe(Callable.Compute.Sessions.olderPage)   // OlderPageComputePayload -> OlderTurnsPage?
    .pipe(note: "Switch: nil = skip while in flight / no older turns / never digested (OlderPage+Switch)") {
        (_: Kernel, page: OlderTurnsPage?) -> Verb<OlderTurnsPage> in
        olderPageSwitch(id: payload.id, page: page)
    }
    .effect(note: "claim: mark isLoadingOlder (the sentinel's spinner + double-fire guard)") { kernel, page in
        await kernel.buffer.mutate(ConversationState.self) {
            $0.isLoadingOlder.insert(page.sessionID)
        }
    }
    .fork(
        pipeline(note: "b1: keep the page as-is") {
            (_: Kernel, page: OlderTurnsPage) -> Verb<OlderTurnsPage> in
            .next(page)
        }.seal(),
        pipeline(note: "b2: read exactly the page's byte ranges") {
            (_: Kernel, page: OlderTurnsPage) -> Verb<OlderTurnsPage> in
            .next(page)
        }
        .map(note: "build the readSlices payload from the page") { page in
            ReadSlicesPayload(
                ref: page.indexed.ref,
                stamp: page.indexed.stamp,
                ranges: page.slices.flatMap(\.lines)
            )
        }
        .pipe(Callable.Infrastructure.History.readSlices)
        .seal(),
        note: "A ⇒ B,C — the page flows on while its byte ranges are read; joined as a flat (page, lines) pair"
    )
    .pipe(note: "buffer.read(SubagentsState) — assemble the parseTurnSlices payload (includeSidechain follows whether this id is a subagent's own agentID: a subagent tab's older pages must re-materialize the same isSidechain: true lines its digest kept)") {
        (kernel: Kernel, pair: (OlderTurnsPage, [String])) -> Verb<ParseTurnSlicesPayload> in
        let includeSidechain = await kernel.buffer.read(SubagentsState.self).meta(forAgentID: pair.0.sessionID) != nil
        return .next(ParseTurnSlicesPayload(
            sessionID: pair.0.sessionID,
            slices: pair.0.slices,
            lines: pair.1,
            includeSidechain: includeSidechain
        ))
    }
    .pipe(Callable.Compute.History.parseTurnSlices)   // ParseTurnSlicesPayload -> OlderTurnsParsed
    .effect(note: "prepend the page to turns, shrink older by the consumed slices, clear isLoadingOlder (applyOlderPage)") { kernel, parsed in
        await kernel.buffer.mutate(ConversationState.self) {
            $0.applyOlderPage(parsed)
        }
    }
    .seal()
}

/// Executor: forward-drive the pipe; on a stale index (file rewritten under
/// the byte ranges) clear the in-flight flag and re-digest instead of
/// failing — every other error also clears the flag before surfacing.
/// Re-digesting a subagent tab's id goes through
/// `loadSubagentConversation`, never `loadSessionConversation` — the latter
/// would try `Infrastructure.Sessions.resolve` against an agentID and fail.
package func loadOlderSessionTurns(_ kernel: Kernel, _ payload: LoadOlderTurnsPayload) async throws {
    do {
        try await kernel.run(loadOlderTurnsPipe(payload), payload)
    } catch is StaleHistoryIndexError {
        await clearOlderLoadFlag(kernel, id: payload.id)
        if await kernel.buffer.read(SubagentsState.self).meta(forAgentID: payload.id) != nil {
            try await loadSubagentConversation(kernel, payload.id)
        } else {
            try await loadSessionConversation(kernel, LoadConversationPayload(id: payload.id))
        }
    } catch {
        await clearOlderLoadFlag(kernel, id: payload.id)
        throw error
    }
}

private func clearOlderLoadFlag(_ kernel: Kernel, id: SessionID) async {
    await kernel.buffer.mutate(ConversationState.self) {
        $0.isLoadingOlder.remove(id)
    }
}
