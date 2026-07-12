import Kernel
import Contract

/// Watch-mode translations of the SAME decisions `loadSessionConversationPipe`'s
/// existing Switches translate (`StreamingOwnership+Switch.swift`,
/// `HydrationPreflight+Switch.swift`, `HydrationVerdict+Switch.swift`) — no
/// new Compute decision, only the destination verbs differ. Where normal
/// mode treats "nothing to do" as `.abort` (a one-shot browse gesture — a
/// re-dispatch is cheap and re-decides fresh), watch mode treats it as
/// "re-arm the loop" (`.divert` back into `watchLoopPipe`, or into
/// `cleanupWatchPipe` for a vanished file) — the invariant `WatchLoop.swift`
/// documents: a watch-mode reload has no abort except the one `.vanished`
/// cleanup path.
///
/// Grouped in one `+WatchMode` sibling rather
/// than four separate `<Decision>+Switch.swift` files: all four exist only
/// because of this one shared thread (translating a normal-mode "skip"
/// abort into a watch-mode "re-arm" divert), so keeping them together keeps
/// that thread visible.
///
/// `watchSessionPreflightSwitch` is a fourth, distinct decision translation:
/// `watchSessionPipe`'s OWN preflight (before any `WatchHandle` exists yet),
/// as opposed to `watchHydrationPreflightSwitch` below (the watch LOOP's
/// reload-time preflight, once a handle already exists) — same Optional
/// decision, different exit pipe (no handle to release).

/// `StreamingOwnership+Switch`'s watch-mode twin: `.streaming` re-arms
/// (`.divert(watchLoopPipe(cursor), cursor)` — the file is fine, nothing to
/// hydrate this pass, just wait for the next signal) instead of aborting.
package func watchStreamingOwnershipSwitch(cursor: WatchCursor, status: RunStatus?) -> Verb<SessionRef> {
    guard status != .streaming else {
        return .divert(Diversion(watchLoopPipe(cursor), cursor))
    }
    return .next(.id(cursor.id))
}

/// `HydrationPreflight+Switch`'s watch-mode twin: a gone file detours into
/// `cleanupWatchPipe` (ends the loop, records `.vanished`) instead of
/// aborting.
package func watchHydrationPreflightSwitch(cursor: WatchCursor, ref: SessionFileRef?) -> Verb<SessionFileRef> {
    guard let ref else {
        return .divert(Diversion(cleanupWatchPipe(cursor), cursor))
    }
    return .next(ref)
}

/// `HydrationVerdict+Switch`'s watch-mode twin: an unchanged file re-arms
/// (`.divert(watchLoopPipe(cursor), cursor)` — nothing to digest, nothing
/// changed) instead of aborting.
package func watchHydrationVerdictSwitch(cursor: WatchCursor, ref: SessionFileRef, verdict: Bool) -> Verb<SessionFileRef> {
    guard verdict else {
        return .divert(Diversion(watchLoopPipe(cursor), cursor))
    }
    return .next(ref)
}

/// `watchSessionPipe`'s own preflight (`WatchSession.swift`) — reuses
/// `HydrationPreflightSwitch`'s decision (a bare Optional ref), translated to
/// THIS caller's own lightweight exit: no `WatchHandle` exists yet at this
/// point (the file vanished before `Infrastructure.History.watch` was ever
/// called), so the exit pipe has no handle to release — unlike
/// `cleanupWatchPipe`, which the watch LOOP's own preflight
/// (`watchHydrationPreflightSwitch` above) diverts into once a handle does
/// exist.
package func watchSessionPreflightSwitch(id: SessionID, ref: SessionFileRef?) -> Verb<SessionFileRef> {
    guard let ref else {
        return .divert(Diversion(watchPreflightVanishedExitPipe(id), id))
    }
    return .next(ref)
}
