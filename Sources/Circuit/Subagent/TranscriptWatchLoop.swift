import Kernel
import Contract

/// Pipeline: `Infrastructure.History.nextChange ▶ Switch(.changed → divert(reloadSubagentTranscriptPipe) | .vanished → divert(cleanupWatchPipe) | .stopped → abort)`
///
/// The self-divert loop behind the subagent-transcript live-tail —
/// the `Sessions/WatchLoop.swift` shape applied to a subagent's own
/// transcript file. `watchTranscriptPipe`'s Bridge enters it once; every
/// re-arm (`reloadSubagentTranscriptPipe`'s success path, this loop's own
/// `.changed` translation) diverts straight back in. The framework
/// guarantees a self-divert is an iteration, not a recursion (O(1) stack) —
/// never rewrite this as a recursive call.
///
/// **`.vanished` diverts into `cleanupWatchPipe` — reused VERBATIM from
/// `Sessions/WatchLoop.swift`**, not a subagent-specific copy: that pipe is
/// already fully generic over `WatchCursor`/`WatchHandlesState`/
/// `Infrastructure.History.unwatch` (settle `lastExit=.vanished`, release the
/// FD, abort — no managed-session-specific step anywhere in it), so writing a
/// second copy here would be exactly the duplicated logic `arch-circuit.md`
/// forbids.
package func subagentTranscriptWatchLoopPipe(_ cursor: WatchCursor) -> Pipe<WatchCursor, Void> {
    pipeline(note: "project the watch handle — the Switch below still builds its Diversions from the captured cursor, not this stage's own flowing value") {
        (_: Kernel, cursor: WatchCursor) -> Verb<WatchHandle> in
        .next(cursor.handle)
    }
    .pipe(Callable.Infrastructure.History.nextChange)   // WatchHandle -> SessionFileChangeSignal
    .pipe(note: "Switch: .changed re-arms via reloadSubagentTranscriptPipe; .vanished detours into cleanupWatchPipe (reused verbatim from Sessions/WatchLoop.swift); .stopped ends the loop (unwatch already released, though no explicit unwatch command exists yet for this watch — Task cancellation is the only stop path)",
          divertsTo: ["Circuit.Subagent.reloadTranscript", "Circuit.Sessions.cleanupWatch"]) {
        (_: Kernel, signal: SessionFileChangeSignal) -> Verb<Void> in
        switch signal {
        case .changed:
            return .divert(Diversion(reloadSubagentTranscriptPipe(cursor), cursor))
        case .vanished:
            return .divert(Diversion(cleanupWatchPipe(cursor), cursor))
        case .stopped:
            return .abort(())
        }
    }
    .seal()
}

/// Pipeline: `appendingSubagentReloadStages ▶ divert(subagentTranscriptWatchLoopPipe) — re-arm on success too`
///
/// Watch mode's counterpart to `loadSubagentConversationPipe`
/// (`LoadConversation.swift`): the SAME shared reload stage sequence
/// (`appendingSubagentReloadStages`), with its terminal stage — unlike the
/// one-shot load, which just seals after the digest effect — diverting back
/// into `subagentTranscriptWatchLoopPipe` for re-arm (a successful reload is
/// not a reason to stop watching).
package func reloadSubagentTranscriptPipe(_ cursor: WatchCursor) -> Pipe<WatchCursor, Void> {
    pipeline(note: "head: the WatchCursor enters (subagentTranscriptWatchLoopPipe's .changed re-arm)") {
        (_: Kernel, cursor: WatchCursor) -> Verb<SessionID> in
        .next(cursor.id)
    }
    .appendingSubagentReloadStages(agentID: cursor.id)
    .pipe(note: "re-arm: a successful reload ALSO re-arms the watch loop", divertsTo: ["Circuit.Subagent.transcriptWatchLoop"]) {
        (_: Kernel, _: ConversationDigest) -> Verb<Void> in
        .divert(Diversion(subagentTranscriptWatchLoopPipe(cursor), cursor))
    }
    .seal()
}
