import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the older-page resolve (`Compute.Sessions.olderPage`, pure and unit-tested
/// in Tests/ComputeTests) onto verbs. Named for the **decision**, not a
/// destination.
///
/// The decision arrives as *data* (an Optional page) from the preceding
/// `.pipe` stage, which called the resolve symbol on the buffer state a
/// `.read` stage paired in and consumed inside its adapt closure — the id
/// travels as a captured parameter, so this function is pure translation, no
/// kernel, no calls:
/// - `nil` (a page already in flight, no older turns left, or a
///   never-digested session) → `.abort` with an empty `OlderTurnsParsed` for
///   the pipe's output type: the sentinel fires on appearance, so a no-op
///   dispatch must stay silent — never a banner.
/// - a page → it flows on into the claim effect and the slice read.
package func olderPageSwitch(id: SessionID, page: OlderTurnsPage?) -> Verb<OlderTurnsPage> {
    guard let page else {
        return .abort(OlderTurnsParsed(
            sessionID: id, consumedSlices: 0, turns: []
        ) as Any)
    }
    return .next(page)
}
