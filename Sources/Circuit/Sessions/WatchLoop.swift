import Kernel
import Contract

/// Pipeline: `Infrastructure.History.nextChange(cursor.handle) ▶ Switch(signal): .changed → divert(reloadRewatchPipe) | .vanished → divert(cleanupWatchPipe) | .stopped → abort`
///
/// The self-divert loop behind reflecting external file updates — the
/// `Agent/StreamLoop.swift` shape applied to a kqueue signal instead of a
/// stdout line: `watchSessionPipe`
/// (`WatchSession.swift`) enters it once via the shared Bridge
/// (`WatchLoopPipe+Bridge.swift`); every re-arm (a successful reload, an
/// unchanged file, a `.streaming` session) diverts straight back in without
/// the Bridge (the Bridge is only the loop's single top-level entry point,
/// mirroring `streamLoopBridgePipe`'s role for `startAgent`/`resumeAgent`/
/// `rewindAgent`). The framework guarantees a self-divert is an *iteration*,
/// not a recursion (O(1) stack) — never rewrite this as a recursive call.
///
/// **Invariant this loop upholds**: a watch-mode reload has NO abort except
/// the one `.vanished` cleanup path. Where `loadConversation`'s 3 existing
/// Switches treat "nothing to do" as `.abort` (skip — the dispatch already
/// ended), the watch-mode twins (`WatchMode+Switch.swift`) treat the SAME
/// decisions as "re-arm" (`.divert` back into this loop) — a watch-mode
/// pipe that aborted on a skip would silently kill the loop, leaving the tab
/// unwatched with no signal to Presentation that anything went wrong.
package func watchLoopPipe(_ cursor: WatchCursor) -> Pipe<WatchCursor, Void> {
    pipeline(note: "project the watch handle — the Switch below still builds its Diversions from the captured cursor, not this stage's own flowing value; identity travels as a parameter") {
        (_: Kernel, cursor: WatchCursor) -> Verb<WatchHandle> in
        .next(cursor.handle)
    }
    .pipe(Callable.Infrastructure.History.nextChange)   // WatchHandle -> SessionFileChangeSignal
    .pipe(note: "Switch: .changed re-arms via the shared reload stages (reloadRewatchPipe); .vanished detours into cleanup (cleanupWatchPipe); .stopped ends the loop — unwatchSession already cleaned up + wrote lastExit",
          divertsTo: ["Circuit.Sessions.reloadRewatch", "Circuit.Sessions.cleanupWatch"]) {
        (_: Kernel, signal: SessionFileChangeSignal) -> Verb<Void> in
        switch signal {
        case .changed:
            return .divert(Diversion(reloadRewatchPipe(cursor), cursor))
        case .vanished:
            return .divert(Diversion(cleanupWatchPipe(cursor), cursor))
        case .stopped:
            return .abort(())
        }
    }
    .seal()
}

/// Pipeline: `appendingSharedReloadStages(watch-mode Switches) ▶ divert(watchLoopPipe) — re-arm on success too`
///
/// Watch mode's counterpart to `loadSessionConversationPipe`
/// (`LoadConversation.swift`): the SAME shared reload stage sequence
/// (`appendingSharedReloadStages`, `ReloadConversationStages.swift`), with
/// its 3 Switches replaced by the watch-mode versions
/// (`WatchMode+Switch.swift`), and its terminal stage — unlike normal mode,
/// which just seals after the digest effect — diverting back into
/// `watchLoopPipe` for re-arm: a successful reload is not a reason to stop
/// watching.
package func reloadRewatchPipe(_ cursor: WatchCursor) -> Pipe<WatchCursor, Void> {
    pipeline(note: "head: the WatchCursor enters (watchLoopPipe's .changed re-arm)") {
        (_: Kernel, cursor: WatchCursor) -> Verb<SessionID> in
        .next(cursor.id)
    }
    .appendingSharedReloadStages(
        id: cursor.id,
        streamingSwitch: { status in watchStreamingOwnershipSwitch(cursor: cursor, status: status) },
        preflightSwitch: { ref in watchHydrationPreflightSwitch(cursor: cursor, ref: ref) },
        verdictSwitch: { ref, verdict in watchHydrationVerdictSwitch(cursor: cursor, ref: ref, verdict: verdict) }
    )
    .pipe(note: "re-arm: a successful reload ALSO re-arms the watch loop (unlike normal mode, which just seals here)",
          divertsTo: ["Circuit.Sessions.watchLoop"]) {
        (_: Kernel, _: ConversationDigest) -> Verb<Void> in
        .divert(Diversion(watchLoopPipe(cursor), cursor))
    }
    .seal()
}

/// Pipeline: `effect(WatchHandlesState.end(ifCurrent:) + lastExit=.vanished) ▶ tap(Infrastructure.History.unwatch) ▶ abort`
///
/// The cleanup Switch (`watchHydrationPreflightSwitch`) only *selects*
/// diverting here — the actual cleanup work lives in this separate pipe, so
/// the Switch stays a pure translation (arch-circuit-switch: "a Switch
/// translates; it never decides" — and never performs effects either). This
/// path runs entirely inside the loop's own `divert` (no other Task races to
/// read the buffer at this exact moment the way `unwatchSessionPipe`'s
/// caller-initiated stop can), so ordering here is simple: settle the exit
/// reason, THEN release the kqueue FD, then end.
package func cleanupWatchPipe(_ cursor: WatchCursor) -> Pipe<WatchCursor, Void> {
    pipeline(note: "head: the WatchCursor enters (watchHydrationPreflightSwitch's divert target — reload-time preflight found the file gone)") {
        (_: Kernel, cursor: WatchCursor) -> Verb<WatchCursor> in
        .next(cursor)
    }
    .effect(note: "WatchHandlesState.end(ifCurrent:) + lastExit=.vanished — before the tap releases the FD") { kernel, cursor in
        await kernel.buffer.mutate(WatchHandlesState.self) {
            $0.end(cursor.id, ifCurrent: cursor.handle)
            $0.lastExit[cursor.id] = .vanished
        }
    }
    .map(note: "project the handle — nothing downstream needs the rest of the cursor") { $0.handle }
    .pipe(Callable.Infrastructure.History.unwatch)               // release the kqueue FD (idempotent)
    .pipe(note: "vanished-exit — the loop ends here, no re-arm") {
        (_: Kernel, _: Void) -> Verb<Void> in
        .abort(())
    }
    .seal()
}
