import Foundation

/// Feature-unit Store for detected subagents. Keyed
/// by parent session — every map is per-`SessionID`/per-`agentID`, so N
/// parallel subagent watch loops write disjoint keys. Written by
/// `Circuit.Subagent.watchSubagents` (`bySession`/`runStatus`'s detection-time
/// values) and by the settle-time sweep + task-notification taps
/// (`runStatus`'s `.running` → `.done` transitions — see
/// `markAllRunningDone`'s doc); `lastExit` is read by `SessionsViewModel`'s
/// reconciler (the busy-loop gate — see `SubagentWatchExitReason`'s doc).
/// `bySession`/`runStatus` are read by Presentation too: the
/// parent tab's "Subagent n" badge (`SessionsViewModel.subagents(for:)`)
/// and the subagent tab's status dot (`SessionsViewModel.status(of:)`).
/// App must `allocate` it.
package struct SubagentsState: Sendable {
    /// Every subagent detected under one parent session, in detection order
    /// (each reload pass's batch is internally sorted by
    /// `Compute.Subagent.diffSubagents` — `modifiedAt` ascending, `agentID`
    /// tiebreak — and appended after whatever was already known).
    package var bySession: [SessionID: [SubagentMeta]]
    /// One subagent's run status, keyed by `agentID` (not by session — an
    /// agentID is unique across the whole store). Initialized at detection
    /// time (see `addDetected`); the `.running` → `.done` transition on a
    /// matching parent-jsonl task-notification is `markDone`'s to own.
    package var runStatus: [String: SubagentRunStatus]
    /// One session's subagent-watch loop's last exit reason — the scaled-down
    /// sibling of `WatchHandlesState.lastExit` (no ABA-guarded handle to
    /// release here, so no separate buffer state is warranted). Written by
    /// `Circuit.Subagent.watchSubagents`'s pipe/executor before the loop
    /// ends; read (and reset to `nil` on tab close) by `SessionsViewModel`.
    package var lastExit: [SessionID: SubagentWatchExitReason]
    /// Monotonic per-session watch-attempt counter —
    /// `SessionsViewModel.awaitSubagentWatchSettled`'s
    /// completion-detection need: `lastExit` alone can revert to `nil` then
    /// straight to a NEW value inside one fast attempt, a transition an async
    /// `Task`-side observer can race past entirely (never see the transient
    /// `nil`). `generation` only ever increases — bumped by
    /// `watchSubagentsPipe`'s head effect, in the SAME atomic `buffer.mutate`
    /// as the `lastExit = nil` reset — so "the current value is greater than
    /// my pre-dispatch snapshot" is always a correct, non-racy "a newer
    /// attempt has begun" signal, regardless of how fast the attempt runs or
    /// when the observer's first check happens to land.
    package var generation: [SessionID: Int]

    package init(
        bySession: [SessionID: [SubagentMeta]] = [:],
        runStatus: [String: SubagentRunStatus] = [:],
        lastExit: [SessionID: SubagentWatchExitReason] = [:],
        generation: [SessionID: Int] = [:]
    ) {
        self.bySession = bySession
        self.runStatus = runStatus
        self.lastExit = lastExit
        self.generation = generation
    }

    /// Insert one reload pass's newly-detected subagents (already in their
    /// intended publish order) and initialize each new agentID's
    /// `runStatus`. `parentIsStreaming` is the caller's own read of
    /// `ConversationState.status[parentSessionID] == .streaming` at THIS
    /// detection moment — the one-shot classification this state models:
    /// a subagent can only run while its parent process
    /// is alive, so one detected while the parent is NOT `.streaming` is
    /// provably already finished (`.done`), while one detected during a live
    /// stream is presumed still running (`.running`) until a
    /// task-notification match downgrades it.
    package mutating func addDetected(_ metas: [SubagentMeta], parentIsStreaming: Bool) {
        for meta in metas {
            bySession[meta.parentSessionID, default: []].append(meta)
            runStatus[meta.agentID] = parentIsStreaming ? .running : .done
        }
    }

    /// The one-shot lookup a subagent tab's Circuit pipelines resolve
    /// `transcriptPath` from, given only the agentID —
    /// `bySession` is keyed by PARENT session, so this is a flat scan across
    /// every parent's list. `meta.json` is write-once (never rewritten), so
    /// the first match is authoritative; an agentID's uniqueness across the
    /// whole store is the same assumption `runStatus`'s flat `[String: …]`
    /// keying already makes.
    package func meta(forAgentID agentID: String) -> SubagentMeta? {
        for metas in bySession.values {
            if let match = metas.first(where: { $0.agentID == agentID }) { return match }
        }
        return nil
    }

    /// One parent's still-`.running` subagents (the live-tail scan
    /// tap, `Sessions/ReloadConversationStages.swift`) — `bySession[parentSessionID]`
    /// filtered by `runStatus`. Once every subagent of a long-lived open tab
    /// has settled, this is empty, letting the caller skip scanning raw jsonl
    /// lines for task-notifications entirely on every future reload —
    /// `markAllRunningDone`'s settle-time sweep is what actually guarantees
    /// every subagent reaches `.done`, so this tap's only job is immediacy.
    package func runningSubagents(forParent parentSessionID: SessionID) -> [SubagentMeta] {
        (bySession[parentSessionID] ?? []).filter { runStatus[$0.agentID] == .running }
    }

    /// Sweep every `.running` subagent of one parent to `.done` in one pass
    /// (the settle-time sweep — see `ConversationState.settle`'s 4
    /// call sites) — the mechanical "the parent can only run a subagent while
    /// it is itself alive" invariant applied at the moment the PARENT settles,
    /// closing every window the task-notification scan taps can miss (a
    /// window-scrolled-past notification, a race before `bySession` is
    /// populated). A no-op for a parent with no detected subagents, or none
    /// still `.running`. Never touches another parent's agentIDs.
    package mutating func markAllRunningDone(forParent parentSessionID: SessionID) {
        guard let metas = bySession[parentSessionID] else { return }
        for meta in metas where runStatus[meta.agentID] == .running {
            runStatus[meta.agentID] = .done
        }
    }

    /// Match one task-notification's `toolUseID` against one parent's known
    /// subagents and flip the matching one to `.done` — the match-then-place
    /// idiom `ConversationState.applyToolResults` already establishes,
    /// applied here so the live-tail's task-notification tap
    /// (`Agent/StreamLoop.swift`) is a plain `buffer.mutate` call rather than
    /// a Circuit-side predicate. A miss (unknown `toolUseID`, or no
    /// subagents detected yet for this parent) is a no-op — see
    /// `markAllRunningDone`'s doc for why a miss here is never a correctness
    /// bug, only lost immediacy.
    package mutating func markDone(matchingToolUseID toolUseID: String, forSession parentSessionID: SessionID) {
        guard let agentID = bySession[parentSessionID]?.first(where: { $0.toolUseID == toolUseID })?.agentID
        else { return }
        runStatus[agentID] = .done
    }
}
