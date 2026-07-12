import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the active-run gate — does `ActiveRunsState` still hold a live handle for
/// this session? — onto verbs. Named for the **decision**, not a destination.
///
/// The decision arrives as *data* (a bare `StreamHandle?`) from a preceding
/// stage's direct `kernel.buffer.read(ActiveRunsState.self)` — the id travels
/// as a captured parameter (identity travels as a parameter), so this
/// function is pure translation, no kernel, no calls:
/// - no handle → `.abort(id)`: the run already ended and the release cleared
///   the entry — a stale Stop click is silently done, not an error. (The
///   stop symbol itself is idempotent on the Infrastructure side too, so the
///   gate+stop pair cannot race into a throw.)
/// - a handle → the (handle, id) pair flows on as the `StreamCursor` the
///   settle/stop/release stages key off.
package func activeRunGateSwitch(id: SessionID, handle: StreamHandle?) -> Verb<StreamCursor> {
    guard let handle else {
        return .abort(id as Any)
    }
    return .next(StreamCursor(handle: handle, sessionID: id))
}
