import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// `Compute.Agent.reconciledMeta`'s Optional decision — could the minted
/// record be found and rebuilt under the real id? — onto verbs. Named for the
/// **decision**, not a destination.
///
/// The decision arrives riding on the flat pair the fork + Emitter assembled
/// (`HandshakeReconcileGather+Emitter` zips b1's untouched handshake with b2's
/// resolved record) — so this is a pure function: no kernel, no calls.
/// - `nil` (no record persisted under the minted id — nothing to fix) → back
///   into `streamLoopPipe()` untouched; the run streams on regardless.
/// - rebuilt → the cursor + reconciled record flow on to the save tap and the
///   `SessionsState.reconcile` publish (the intermediate catalog `reconciliationLookupPipe`
///   read has already served its purpose and was dropped inside that branch).
package func handshakeReconciliationSwitch(
    _ gathered: HandshakeReconcileGather
) -> Verb<(cursor: StreamCursor, reconciled: SessionMeta)> {
    guard let reconciled = gathered.reconciled else {
        return .divert(Diversion(streamLoopPipe(), gathered.shake.cursor))
    }
    return .next((cursor: gathered.shake.cursor, reconciled: reconciled))
}
