import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the delete verdict (`Compute.Sessions.deleteVerdict`, pure and unit-tested
/// in Tests/ComputeTests) onto verbs. Named for the **decision**, not a
/// destination.
///
/// The decision arrives as *data* (a bare Bool) from the preceding hand-
/// written verb stage, which reads the status off the buffer directly
/// (`kernel.buffer.read`) and calls the verdict symbol — so this function
/// itself is pure translation, no kernel, no calls. The id it was keyed on never rode along on the verdict
/// — it is the `deleteSessionPipe(_ payload:)` factory's own captured
/// `payload.id`, passed in here alongside the verdict:
/// - `false` (the session is still `.streaming` — its `claude` child runs
///   under a Presentation-owned Task this pipeline cannot reach) →
///   `.fail(SessionStreamingCannotDeleteError)`: the dispatch error sink
///   surfaces a clear message; Stop, then delete, is the way past it.
/// - `true` → the id flows on into the store delete.
package func deleteVerdictSwitch(id: SessionID, verdict: Bool) -> Verb<SessionID> {
    guard verdict else {
        return .fail(SessionStreamingCannotDeleteError(id: id))
    }
    return .next(id)
}
