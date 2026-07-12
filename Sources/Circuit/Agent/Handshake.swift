import Kernel
import Contract

/// Pipeline: `head (pass-through entry) ▶ fork(keep-handshake, Compute.Stream.mcpServerFailureWarning) ▶ effect(KernelErrorState banner) ▶ HandshakeDrift+Switch (no drift → straight back to the loop) ▶ fork(keep-handshake, Infrastructure.Sessions.listManaged) ▶ Compute.Agent.reconciledMeta + flatten (→ HandshakeReconcileGather) ▶ HandshakeReconciliation+Switch ▶ Infrastructure.Sessions.save (tap \.reconciled) ▶ effect(SessionsState.reconcile) ▶ map(→ StreamCursor) ▶ .divert(→ streamLoopPipe)`
///
/// The init-handshake detour: `StreamInitRoute+Switch` diverts the loop's one
/// `system/init` line (once per spawned child — never on the per-line hot
/// path) into this pipe, and every exit re-diverts into `streamLoopPipe()` —
/// a detour on the loop's cycle, so the framework's iteration guarantee
/// (O(1) stack) holds across the round trip. The detour owns the two saga
/// jobs the handshake carries:
///
/// - **Permission-server health** (`Compute.Stream.mcpServerFailureWarning` —
///   the handshake's `mcp_servers` is the CLI's own report of whether it
///   accepted our `--mcp-config`): a present-but-failed `gazzo` server means
///   the permission dialog can never appear for this run — raise the global
///   banner (the same channel `publishAgentRunFailure` uses) instead of
///   degrading silently.
/// - **Drifted-id reconcile**: spawning with `--session-id <minted>` pins
///   Claude Code's own id to ours, so the handshake normally just confirms
///   it. If they ever diverge (CLI drift), persist the managed record under
///   the *real* id too — resume must target what Claude Code wrote, and the
///   fix cannot wait for the run's end (a crash mid-stream would lose it).
///   The save is the visible `.tap(Sessions.save)` stage every other persist
///   in the codebase uses — "drift is corrected once, at stream head" now
///   reads off the pipe shape.
///
/// Two `fork`s, two different shapes — no `Carried` anywhere in this pipe:
///
/// - **The warning fork** is A ⇒ B,C: the health verdict is *derived from*
///   `shake` (`MCPServerWarningComputePayload` reads its `handshake` and
///   `cursor.sessionID`), and `shake` itself must keep flowing to every later
///   stage — b1 passes it through untouched, b2 computes the verdict from it,
///   and the join is a flat `(shake, warning)` pair.
/// - **The reconcile fork** (`listManaged`) is A,B — no dependency: the
///   handshake's ids (from *before* the catalog read) and the catalog
///   (`Infrastructure.Sessions.listManaged`, payload-less — nothing about
///   `shake` feeds it) have no causal relationship; only their
///   *combination* (in `Compute.Agent.reconciledMeta`) means anything. b1
///   passes `shake` through untouched, b2 is the payload-less `listManaged`
///   call, and the join is a flat tuple.
// MARK: - Fork branches (the reconcile gather)

package func handshakePipe() -> Pipe<StreamHandshake, AgentResult> {
    pipeline(note: "head — the detour's entry (StreamInitRoute+Switch diverts here with cursor + handshake)") {
        (_: Kernel, shake: StreamHandshake) -> Verb<StreamHandshake> in
        .next(shake)
    }
    .fork(
        pipeline(note: "b1: keep the handshake as-is") {
            (_: Kernel, shake: StreamHandshake) -> Verb<StreamHandshake> in
            .next(shake)
        }.seal(),
        pipeline(note: "b2: permission-server health verdict — the handshake's mcp_servers is the CLI's own report") {
            (_: Kernel, shake: StreamHandshake) -> Verb<StreamHandshake> in
            .next(shake)
        }
        .map(note: "build the mcpServerFailureWarning payload from the flowing handshake") {
            MCPServerWarningComputePayload(handshake: $0.handshake, sessionID: $0.cursor.sessionID)
        }
        .pipe(Callable.Compute.Stream.mcpServerFailureWarning)
        .seal(),
        note: "A ⇒ B,C — the handshake flows on while its health verdict is computed; joined as a flat (shake, warning) pair"
    )
    .effect(note: "publish: a present-but-failed gazzo MCP server raises the global banner (KernelErrorState)") { kernel, pair in
        if let warning = pair.1 {
            await kernel.buffer.mutate(KernelErrorState.self) {
                $0.message = warning
            }
        }
    }
    .map(note: "→ StreamHandshake (the warning is placed; the pair unwraps)") { $0.0 }
    .pipe(note: "Switch: reported id == minted id (the pinned path) → straight back to the loop, skipping the listManaged read entirely; drift → the reconcile stages (HandshakeDrift+Switch)",
          divertsTo: ["Circuit.Agent.streamLoop"]) {
        (_: Kernel, shake: StreamHandshake) -> Verb<StreamHandshake> in
        handshakeDriftSwitch(shake)
    }
    .fork(
        pipeline(note: "b1: keep the handshake as-is") {
            (_: Kernel, shake: StreamHandshake) -> Verb<StreamHandshake> in
            .next(shake)
        }.seal(),
        pipeline(note: "b2: listManaged — payload-less, no causal dependency on the handshake") {
            (_: Kernel, shake: StreamHandshake) -> Verb<StreamHandshake> in
            .next(shake)
        }
        .map(note: "listManaged is payload-less — discard the handshake for this branch") { _ in () }
        .pipe(Callable.Infrastructure.Sessions.listManaged)
        .seal(),
        note: "A,B (no dependency) — the handshake and the managed catalog, joined as a flat tuple"
    )
    .fork(
        pipeline(note: "b1: keep (shake, managed) as-is") {
            (_: Kernel, pair: (StreamHandshake, [SessionMeta])) -> Verb<(StreamHandshake, [SessionMeta])> in
            .next(pair)
        }.seal(),
        pipeline(note: "b2: Compute.Agent.reconciledMeta — rebuild the record under the REAL id") {
            (_: Kernel, pair: (StreamHandshake, [SessionMeta])) -> Verb<(StreamHandshake, [SessionMeta])> in
            .next(pair)
        }
        .map(note: "project the reconciledMeta payload") { pair in
            ReconciledMetaComputePayload(
                reportedID: pair.0.handshake.claudeSessionID,
                mintedID: pair.0.cursor.sessionID,
                managed: pair.1
            )
        }
        .pipe(Callable.Compute.Agent.reconciledMeta)
        .seal(),
        note: "A,B — reconciledMeta runs on (reportedID, mintedID, managed) while (shake, managed) flows on; joined as a flat tuple, flattened below"
    )
    .map(note: "flatten the fork join into HandshakeReconcileGather (the pipe is Carried-free end to end)") { joined in
        HandshakeReconcileGather(shake: joined.0.0, reconciled: joined.1)
    }
    .pipe(note: "Switch: no minted record to rebuild (nil) → back to the loop untouched; rebuilt → cursor + reconciled flow on (HandshakeReconciliation+Switch)",
          divertsTo: ["Circuit.Agent.streamLoop"]) {
        (_: Kernel, gathered: HandshakeReconcileGather) -> Verb<(cursor: StreamCursor, reconciled: SessionMeta)> in
        handshakeReconciliationSwitch(gathered)
    }
    .fork(
        pipeline(note: "b1: keep the (cursor, reconciled) pair as-is") {
            (_: Kernel, pair: (cursor: StreamCursor, reconciled: SessionMeta)) -> Verb<(cursor: StreamCursor, reconciled: SessionMeta)> in
            .next(pair)
        }.seal(),
        pipeline(note: "b2: persist the reconciled record under the real id — resume must target what Claude Code wrote") {
            (_: Kernel, pair: (cursor: StreamCursor, reconciled: SessionMeta)) -> Verb<(cursor: StreamCursor, reconciled: SessionMeta)> in
            .next(pair)
        }
        .map(note: "project the reconciled record — the save symbol takes SessionMeta, not the whole pair") { $0.reconciled }
        .pipe(Callable.Infrastructure.Sessions.save)
        .seal(),
        note: "A,B — Sessions.save runs on the reconciled record while the whole (cursor, reconciled) pair flows on; joined as a flat tuple, collapsed below"
    )
    .map(note: "collapse — branch B was the persist side effect only") { $0.0 }
    .effect(note: "publish: SessionsState.reconcile — replace the minted row with the real-id record") { kernel, pair in
        let minted = pair.cursor.sessionID
        let reconciled = pair.reconciled
        await kernel.buffer.mutate(SessionsState.self) {
            $0.reconcile(replacingMinted: minted, with: reconciled)
        }
    }
    .map(note: "→ StreamCursor (the loop's payload — what survives the detour)") { $0.cursor }
    .pipe(note: "re-enter the loop — the detour is over (a framework-guaranteed iteration, not a recursion)",
          divertsTo: ["Circuit.Agent.streamLoop"]) {
        (_: Kernel, cursor: StreamCursor) -> Verb<AgentResult> in
        .divert(Diversion(streamLoopPipe(), cursor))
    }
    .seal()
}
