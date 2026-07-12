import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// `watchTranscriptPipe`'s own watch attempt onto verbs — did
/// `Infrastructure.History.watch` open (its contract answers a plain
/// `WatchHandle?` for every caller, never a throw), and if not, has this
/// transcript EVER been digested before (`ConversationState
/// .indexedRef[agentID]`, read alongside by the preceding stage — cheap, so
/// this function itself stays kernel-free)? Named for the **decision**
/// (wait-vs-vanished), not a destination.
///
/// `agentID` travels as a captured parameter (`watchTranscriptPipe`'s own
/// parameter — identity travels as a parameter):
/// - handle found → the `WatchCursor` flows on.
/// - `nil`, never seen before → `.divert(subagentTranscriptAppearanceWaitPipe)`:
///   a fresh tab's FIRST arm attempt can race Claude Code writing the
///   subagent's own `.jsonl` — retry, not a terminal exit.
/// - `nil`, seen before (now gone) → `.divert(watchPreflightVanishedExitPipe)`:
///   genuinely vanished — the managed-session rule ("gone before the watch
///   even started ⇒ vanished") applies here too.
///
/// `WatchSession.swift`'s own use of the same symbol is the fail-fast
/// sibling (`historyWatchMissSwitch`, `.fail` instead of either divert).
package func subagentWatchPreflightSwitch(agentID: SessionID, handle: WatchHandle?, everSeen: Bool) -> Verb<WatchCursor> {
    guard let handle else {
        if everSeen {
            return .divert(Diversion(watchPreflightVanishedExitPipe(agentID), agentID))
        }
        return .divert(Diversion(subagentTranscriptAppearanceWaitPipe(agentID), agentID))
    }
    return .next(WatchCursor(id: agentID, handle: handle))
}
