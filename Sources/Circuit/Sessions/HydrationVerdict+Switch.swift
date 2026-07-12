import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the digest-or-skip verdict (`Compute.Sessions.hydrationVerdict`, pure and
/// unit-tested in Tests/ComputeTests) onto verbs. Named for the **decision**,
/// not a destination.
///
/// The decision arrives as *data* (a bare Bool) riding on a flat `(ref,
/// verdict)` pair — a preceding `fork` (b1: keep the ref as-is, b2: the
/// verdict, computed alongside the status + last-digest stamp a nested
/// `.read` pairs in) joined them, since the ref is minted mid-pipe by
/// `resolveRef` and so cannot be captured on the payload — so this function
/// is pure translation, no kernel, no calls:
/// - `false` ("keep what the buffer has": the file is unchanged since the
///   last digest, or the session went `.streaming` meanwhile) →
///   `.abort(ConversationDigest.skipped())` — a re-dispatch is a no-op, and
///   the filled-in payload cache survives.
/// - `true` → the ref flows on into `Infrastructure.History.index`.
package func hydrationVerdictSwitch(ref: SessionFileRef, verdict: Bool) -> Verb<SessionFileRef> {
    guard verdict else {
        return .abort(ConversationDigest.skipped() as Any)
    }
    return .next(ref)
}
