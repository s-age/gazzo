import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// `Infrastructure.History.read`'s own Optional (the port returns a plain
/// `SessionRaw?` for EVERY caller) onto
/// verbs, for every FAIL-FAST reader. Named for the **decision** (did read
/// find the file?), not a destination.
///
/// `id` travels as a captured parameter where the caller already has one on
/// its payload (`SelectSession`/`ImportSession` — `ref.id` is provably equal
/// to `payload.id` there: the preceding `resolveRef` matched on exactly that
/// id), or as a forked pass-through where it does not (`LoadMoreSessions`/
/// `FetchSessions`'s per-file fan-out only learns the ref at runtime — a
/// `fork(keep-ref, .pipe(read))` keeps it alongside, the same shape
/// `EndingReason.swift`'s own reshaped stages use to keep context alive
/// across a symbol call):
/// - `nil` → `.fail(SessionNotFoundError(id:))`: the file vanished between
///   its listing/resolveRef and this read — a genuine failure for a request
///   that named a concrete session. `SearchCatalog.swift`'s/
///   `EndingReason.swift`'s own uses of the same symbol are the swallow
///   siblings (their own Switch, `.abort`/`.divert` instead of `.fail`).
/// - found → the raw lines flow on.
package func historyReadMissSwitch(id: SessionID, raw: SessionRaw?) -> Verb<SessionRaw> {
    guard let raw else {
        return .fail(SessionNotFoundError(id: id))
    }
    return .next(raw)
}
