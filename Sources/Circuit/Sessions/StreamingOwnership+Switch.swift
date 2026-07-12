import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the streaming-ownership question — does the live divert loop currently own
/// this session's `ConversationState` key? — onto verbs. Named for the
/// **decision**, not a destination.
///
/// The decision arrives as *data* (a bare `RunStatus?`) from a preceding
/// stage's direct `kernel.buffer.read(ConversationState.self)` — the id
/// travels as a captured parameter (identity travels as a parameter), so this
/// function is pure translation, no kernel, no calls:
/// - `.streaming` → `.abort(ConversationDigest.skipped())`: hydration must
///   never race the live loop's writes on that key. (The same compare is
///   re-checked *atomically* inside the final mutate —
///   `ConversationState.applyDigest` — this gate only saves the wasted
///   file pass.)
/// - anything else (any settled status, or no status at all) → the id flows
///   on as the `SessionRef` the resolve stage consumes.
package func streamingOwnershipSwitch(id: SessionID, status: RunStatus?) -> Verb<SessionRef> {
    guard status != .streaming else {
        return .abort(ConversationDigest.skipped() as Any)
    }
    return .next(.id(id))
}
