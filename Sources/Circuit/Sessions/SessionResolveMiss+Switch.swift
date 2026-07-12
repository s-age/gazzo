import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// `Infrastructure.Sessions.resolve`'s own Optional (the port returns a
/// plain `SessionMeta?` for EVERY caller, per the owner's ruling: miss
/// severity is a fact of the calling context, not a fact of the port) onto
/// verbs, for every FAIL-FAST caller. Named for the
/// **decision** (did resolve find the record?), not a destination.
///
/// The decision arrives as *data* from the preceding `.pipe(resolve)` stage;
/// `ref` travels as a captured parameter — every fail-fast caller already
/// builds `.id(<its own SessionID>)` right before this stage (identity
/// travels as a parameter), so this function is pure translation, no kernel,
/// no calls:
/// - `nil` → `.fail(SessionRefNotFoundError(ref:))`: not-found is fatal
///   HERE — `ResumeAgent`/`RewindAgent`/`RenameSession`/`WatchSession`/
///   `ReloadConversationStages` (via `appendingSharedReloadStages`) each name
///   a concrete session; a vanished record must surface on the error banner,
///   never no-op silently.
/// - found → the record flows on.
///
/// Shared by all 5 fail-fast callers — one part, one declared severity.
/// `EndingReason.swift`'s own `resolve` stage is the swallow sibling: same
/// symbol, its own Switch, `.divert` into the settle tail instead of
/// `.fail` — the per-context split the contract inversion exists to make
/// possible without forking the contract itself.
package func sessionResolveMissSwitch(ref: SessionRef, meta: SessionMeta?) -> Verb<SessionMeta> {
    guard let meta else {
        return .fail(SessionRefNotFoundError(ref: ref))
    }
    return .next(meta)
}
