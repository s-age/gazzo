import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the loop-ending decision (`Compute.Stream.loopVerdict`, fetched one stage
/// earlier by `fork(keep-update, loopVerdict)` and joined as a flat
/// `(update, final)` pair alongside the update — so the effect could publish
/// the final status first) onto verbs. Named for the **decision**, not a
/// destination — the fan-out lives in the calling stage's `divertsTo:`.
///
/// A self-divert Switch: its destination set is { abort, `streamLoopPipe()`
/// itself } — re-arming the loop is a framework-guaranteed *iteration*, not a
/// recursion (O(1) stack). No domain inspection happens here: a non-`nil`
/// decision aborts with it, verbatim; `nil` re-arms. The moment this needs to
/// look inside the decision, the logic belongs back in Compute.
package func streamVerdictSwitch(update: StreamLoopUpdate, final: AgentResult?) -> Verb<AgentResult> {
    if let final {
        return .abort(final)
    }
    return .divert(Diversion(streamLoopPipe(), update.cursor))
}
