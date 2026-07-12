import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the spy pane's id → file-ref resolution — did
/// `Infrastructure.History.resolveRef` find the session's native jsonl? —
/// onto verbs. Named for the **decision** (the resolution), not a
/// destination.
///
/// The decision arrives as *data* (a bare Optional) from the preceding
/// `.pipe` stage's lookup; the id travels as a captured parameter (identity
/// travels as a parameter — the caller's `payload.id`, never a re-derive), so
/// this function is pure translation, no kernel, no calls:
/// - `nil` (the file vanished between the listing and the gesture, or —
///   select's `sweepsAll` sweep — never existed anywhere under the history
///   root) → `.fail(SessionNotFoundError)`: a spy gesture names a concrete
///   row, so a gone session surfaces on the error banner rather than
///   no-opping silently.
/// - found → the ref flows on into `Infrastructure.History.read`.
///
/// Shared by `selectSpySessionPipe` and `importSpySessionPipe` — the same
/// decision, the same translation, one part (the
/// `SessionHistoryPreflight+Switch` sharing precedent); only the two pipes'
/// `sweepsAll` request differs, and that lives upstream in the `.map`'s
/// projection.
package func spySessionResolutionSwitch(id: SessionID, ref: SessionFileRef?) -> Verb<SessionFileRef> {
    guard let ref else {
        return .fail(SessionNotFoundError(id: id))
    }
    return .next(ref)
}
