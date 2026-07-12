import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the parse stage's decision (`Compute.Stream.parseEvent` — the event enum IS
/// the decision data) onto the loop's two routes. Named for the **decision**
/// (is this line the init handshake?), not a destination.
///
/// - `.event(.initialized)` → `.divert(handshakePipe())`: the one line per
///   spawned child that needs saga work (MCP-server health warning, drifted-id
///   reconcile) detours off the per-line hot path; the detour's tail re-diverts
///   into `streamLoopPipe()`, so the round trip is still an *iteration*.
/// - everything else → the update flows on, verbatim, to the verdict fork and
///   the publish effect.
///
/// No domain inspection beyond the case match: which route an event takes is
/// exactly what the case *is*.
package func streamInitRouteSwitch(_ update: StreamLoopUpdate) -> Verb<StreamLoopUpdate> {
    guard case .event(.initialized(let handshake)) = update.signal else {
        return .next(update)
    }
    return .divert(Diversion(
        handshakePipe(),
        StreamHandshake(cursor: update.cursor, handshake: handshake)
    ))
}
