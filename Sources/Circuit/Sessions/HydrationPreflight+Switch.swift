import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the hydration preflight lookup — did `Infrastructure.History.resolveRef`
/// find the session's native jsonl? — onto verbs. Named for the **decision**
/// (the preflight), not a destination.
///
/// The decision arrives as *data* (a bare Optional) from the preceding
/// `resolveRef` `.pipe` stage, which made the I/O call — the resolved
/// `SessionMeta` it was keyed on is consumed there and does not ride along,
/// so this function is pure translation, no kernel, no calls. It translates
/// the same *decision* as `SessionHistoryPreflight+Switch` (did
/// `Infrastructure.History.resolveRef` find the file?), opposite
/// temperament — the translation is what differs, so it is its own part:
/// - `nil` (spawn died before Claude Code ever wrote a line, or the history
///   was purged) → `.abort(ConversationDigest.skipped())`: selection is a
///   *browse gesture*, and re-selecting a fileless session must not re-raise
///   an error banner every time — the empty conversation plus the status
///   footer already communicate the state. (Resume/rewind, whose gesture
///   demands a spawn, `.fail` instead — that is the other Switch.)
/// - found → the ref flows on into `Infrastructure.History.index`.
package func hydrationPreflightSwitch(
    _ ref: SessionFileRef?
) -> Verb<SessionFileRef> {
    guard let ref else {
        return .abort(ConversationDigest.skipped() as Any)
    }
    return .next(ref)
}
