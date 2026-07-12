import Kernel
import Contract

/// Pipeline: `id head ▶ effect(ConversationState.removeSession)`
///
/// The one buffer write a subagent tab's close needs that `SessionsViewModel`
/// cannot make directly (`arch-presentation`'s "never write `kernel.buffer`")
/// — the `Circuit.FileMention.release` shape applied to
/// `ConversationState.turns[agentID]`/`status[agentID]`. Reuses
/// `ConversationState.removeSession(_:)` verbatim (already generic over any
/// `SessionID` key, including one an agentID string happens to occupy) — the
/// SAME unbounded-growth discipline `pruneMentionState`/
/// `closeTabsForVanishedSessions` already establish for other per-tab state.
package func releaseSubagentConversationPipe(_ agentID: SessionID) -> Pipe<SessionID, Void> {
    pipeline(note: "head: the agentID enters (SessionsViewModel's tab-close funnel), captured for the effect below") {
        (_: Kernel, _: SessionID) -> Verb<Void> in
        .next(())
    }
    .effect(note: "drop every ConversationState entry keyed by this agentID") { kernel, _ in
        await kernel.buffer.mutate(ConversationState.self) {
            $0.removeSession(agentID)
        }
    }
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func releaseSubagentConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {
    try await kernel.run(releaseSubagentConversationPipe(agentID), agentID)
}
