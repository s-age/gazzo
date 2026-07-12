import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the verdict fork's joined `(update, final)` pair onto the loop's two
/// routes. Named for the **decision** (did the run end on the one shape the
/// stream can't explain itself — an `.ended` signal whose verdict is
/// `.failed`?), not a destination.
///
/// - `.ended` + `final.status == .failed(reason)` → `.divert(endingReasonPipe())`:
///   the jsonl-enrichment lookup chain (`EndingReason.swift`) detours off the
///   main loop; its settle tail publishes the (possibly enriched) status and
///   `.abort(final)`s in this route's place.
/// - everything else — success, stop, non-terminal events — → the pair flows
///   on, verbatim, to the existing publish effect and `StreamVerdict+Switch`.
///
/// No domain inspection beyond the case match: which route a pair takes is
/// exactly what its signal/status cases are.
package func endingReasonRouteSwitch(
    update: StreamLoopUpdate, final: AgentResult?
) -> Verb<(StreamLoopUpdate, AgentResult?)> {
    guard case .ended = update.signal,
          let final,
          case .failed(let reason) = final.status
    else {
        return .next((update, final))
    }
    return .divert(Diversion(
        endingReasonPipe(),
        EndingReasonLookup(final: final, verdictReason: reason)
    ))
}
