import Kernel
import Contract

/// Pipeline: `id head ▶ buffer.read(ConversationState) + StreamingOwnership+Switch (skip while .streaming) ▶ Infrastructure.Sessions.resolve ▶ Infrastructure.History.resolveRef ▶ HydrationPreflight+Switch (file gone → skip) ▶ fork(keep-ref, buffer.read(ConversationState) + Compute.Sessions.hydrationVerdict) ▶ HydrationVerdict+Switch ▶ Infrastructure.History.index ▶ Compute.History.digest ▶ buffer.write(window/older/aggregate/indexedRef)`
///
/// The windowed hydration: ONE full-file pass analyzes every line
/// (roles, tool_result joins, usage aggregation — session-accurate numbers for
/// the composer gauge), but the buffer receives only the tail
/// `ConversationWindow.size` turns, a byte-range index for the older ones
/// (the infinite scroll's pages), and the aggregate — residency is O(window).
/// Tool payloads inside the window are ref'd, not materialized
/// (`ToolUseSummary.payloadRef`); the accordion's first expansion loads them.
///
/// Every gate is a mechanical buffer read plus a pure Switch part — the head
/// stage reads the buffer state directly (`kernel.buffer.read`) and projects
/// its `RunStatus` for the streaming guard, the preceding `resolveRef` lookup
/// answers with the ref itself (nothing else downstream needs to ride along,
/// so it is a plain `.pipe`), a `fork` joins the ref with the verdict
/// computed alongside a nested buffer read (the ref is minted mid-pipe, so it
/// cannot be captured on the payload — a flat `(ref, verdict)` pair instead),
/// and the Switch (kernel-free) only translates:
/// - **Never clobber `.streaming`** (`StreamingOwnership+Switch`): the live
///   divert loop owns that session's `ConversationState` key; hydration must
///   not race it. Re-checked atomically inside the final `.effect`'s
///   `mutate` (`ConversationState.applyDigest`).
/// - **Gone file skips silently** (`HydrationPreflight+Switch`): selection is
///   a browse gesture — re-selecting a fileless session must not re-raise an
///   error banner every time.
/// - **Unchanged file skips** (`Compute.Sessions.hydrationVerdict`, pure and
///   unit-tested in Tests/ComputeTests, translated by
///   `HydrationVerdict+Switch`): same mtime as the stamp — nothing new to
///   read, and the filled-in payload cache survives.

// MARK: - The pipe

/// The pipeline as a value — the payload is captured (its `id` both keys the
/// verdict reads and lands as the `ConversationState` key at the end). The
/// resolve→index→digest→effect sequence itself is
/// `appendingSharedReloadStages` (`ReloadConversationStages.swift`), shared
/// verbatim with watch mode's `reloadRewatchPipe` (`WatchLoop.swift`, feat:
/// reflecting external updates) — only this call's 3 Switch translations
/// (skip = abort) are normal-mode-specific.
package func loadSessionConversationPipe(_ payload: LoadConversationPayload) -> Pipe<LoadConversationPayload, ConversationDigest> {
    pipeline(note: "head: the session id enters (the selection dispatch's payload)") {
        (_: Kernel, payload: LoadConversationPayload) -> Verb<SessionID> in
        .next(payload.id)
    }
    .appendingSharedReloadStages(
        id: payload.id,
        streamingSwitch: { status in streamingOwnershipSwitch(id: payload.id, status: status) },
        preflightSwitch: hydrationPreflightSwitch,
        verdictSwitch: hydrationVerdictSwitch
    )
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes (or deliberately skips)
/// everything itself.
package func loadSessionConversation(_ kernel: Kernel, _ payload: LoadConversationPayload) async throws {
    try await kernel.run(loadSessionConversationPipe(payload), payload)
}
