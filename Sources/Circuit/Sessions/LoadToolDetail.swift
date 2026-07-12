import Kernel
import Contract

/// Pipeline: `request head ▶ buffer.read(ConversationState) + Compute.Sessions.toolDetailRequest + ToolDetailRequest+Switch (nil → abort) ▶ fork(keep-request, Infrastructure.History.readSlices) ▶ Compute.History.decodeToolDetail (→ ToolDetailDecoded, session-keyed) ▶ buffer.write(fill body/result into the turn)`
///
/// The tool accordion's lazy load: windowed hydration never
/// materializes tool payloads — a `ToolUseSummary` carries only its chip data
/// plus a `ToolPayloadRef` naming the bytes that can rebuild the heavy
/// `body`/`result`. The row's first expansion dispatches this; the decoded
/// payload is filled into the buffered turn and **stays there** — the buffer
/// doubles as the cache, so re-expanding never reads the file again. The
/// slice read is A ⇒ B,C — the request's `sessionID`/`toolUseID`/`ref` are
/// still needed once the lines are back — so a `fork` (b1: keep-request
/// pass-through, b2: the `readSlices` call) joins them as a flat
/// `(request, lines)` pair.
///
/// Skips silently (`.abort`) when the tool is already filled (cache hit),
/// carries no ref (live-streamed turns arrive materialized), or the session
/// was never digested — the head stage reads `ConversationState` directly
/// (`kernel.buffer.read`) and calls `Compute.Sessions.toolDetailRequest`,
/// which resolves the read request or decides the skip; the pure
/// `ToolDetailRequest+Switch` only translates `nil` onto `.abort` (keyed off
/// the captured `payload`). A `StaleHistoryIndexError` (file rewritten under
/// the ranges) re-digests instead of failing — the refs are re-minted and
/// the user just expands again.

// MARK: - The pipe

package func loadToolDetailPipe(_ payload: LoadToolDetailPayload) -> Pipe<LoadToolDetailPayload, ToolDetailDecoded> {
    pipeline(note: "read the buffered turns + indexed ref — assemble the toolDetailRequest payload") {
        (kernel: Kernel, _: LoadToolDetailPayload) -> Verb<ToolDetailRequestComputePayload> in
        let state = await kernel.buffer.read(ConversationState.self)
        return .next(ToolDetailRequestComputePayload(
            id: payload.id,
            toolUseID: payload.toolUseID,
            indexed: state.indexedRef[payload.id],
            turns: state.turns[payload.id] ?? []
        ))
    }
    .pipe(Callable.Compute.Sessions.toolDetailRequest)   // ToolDetailRequestComputePayload -> ToolDetailRequest?
    .pipe(note: "Switch: nil = skip (cache hit / ref-less) (ToolDetailRequest+Switch)") {
        (_: Kernel, request: ToolDetailRequest?) -> Verb<ToolDetailRequest> in
        toolDetailRequestSwitch(payload, request)
    }
    .fork(
        pipeline(note: "b1: keep the request as-is") {
            (_: Kernel, request: ToolDetailRequest) -> Verb<ToolDetailRequest> in
            .next(request)
        }.seal(),
        pipeline(note: "b2: read only the payloadRef's line(s) (ref.ranges)") {
            (_: Kernel, request: ToolDetailRequest) -> Verb<ToolDetailRequest> in
            .next(request)
        }
        .map(note: "build the readSlices payload from the request") { request in
            ReadSlicesPayload(ref: request.indexed.ref, stamp: request.indexed.stamp, ranges: request.ref.ranges)
        }
        .pipe(Callable.Infrastructure.History.readSlices)
        .seal(),
        note: "A ⇒ B,C — the request flows on while its line(s) are read; joined as a flat (request, lines) pair"
    )
    .map(note: "pair the lines back onto sides — rebuild body (diff/JSON) + result payload") { pair in
        DecodeToolDetailPayload(
            sessionID: pair.0.sessionID,
            toolUseID: pair.0.toolUseID,
            ref: pair.0.ref,
            lines: pair.1
        )
    }
    .pipe(Callable.Compute.History.decodeToolDetail)              // → ToolDetailDecoded
    .effect(note: "fill body/result into the turn's ToolUseSummary — kept in the buffer afterwards (cache, no eviction)") { kernel, decoded in
        await kernel.buffer.mutate(ConversationState.self) {
            $0.applyToolDetail(decoded.update, for: decoded.sessionID)
        }
    }
    .seal()
}

/// Executor: forward-drive the pipe; a stale index (file rewritten under the
/// ranges) re-digests instead of failing — the refs are re-minted and the
/// accordion loads on the next expansion.
package func loadSessionToolDetail(_ kernel: Kernel, _ payload: LoadToolDetailPayload) async throws {
    do {
        try await kernel.run(loadToolDetailPipe(payload), payload)
    } catch is StaleHistoryIndexError {
        try await loadSessionConversation(kernel, LoadConversationPayload(id: payload.id))
    }
}
