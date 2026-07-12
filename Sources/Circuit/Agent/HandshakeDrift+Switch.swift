import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the handshake's id report onto the detour's two routes. Named for the
/// **decision** (did Claude Code's own session id drift off the minted one?),
/// not a destination.
///
/// Spawning with `--session-id <minted>` pins Claude Code's id to ours, so the
/// handshake normally just confirms it:
/// - reported == minted (the pinned, non-drifted path) → straight back into
///   `streamLoopPipe()`, **skipping the `listManaged` read entirely** — the
///   skip is the documented contract of `ReconciledMetaComputePayload`
///   ("callers check `reportedID != mintedID` *before* building this").
/// - drift (CLI drift, defensive) → the reconcile stages flow on.
///
/// The id compare is translation, not a decision: the handshake *is* the
/// decision data (`Compute.Stream.parseEvent`'s), and equality against the
/// cursor's own key adds no domain meaning of its own.
package func handshakeDriftSwitch(_ shake: StreamHandshake) -> Verb<StreamHandshake> {
    guard shake.handshake.claudeSessionID != shake.cursor.sessionID else {
        return .divert(Diversion(streamLoopPipe(), shake.cursor))
    }
    return .next(shake)
}
