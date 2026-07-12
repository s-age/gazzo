import Foundation

/// Feature-unit Store for the live conversation renderer.
///
/// Keyed by session — every map is per-`SessionID`, so N parallel divert loops
/// write disjoint keys and targeted `mutate`s (append to one session's turns,
/// set one session's status) cannot clobber each other.
/// Written by the `Circuit.Agent` stream loop and the `Circuit.Sessions`
/// hydration/paging pipelines; Presentation only *reads* it.
/// App must `allocate` it.
///
/// Windowing: `turns` holds only the loaded window (the digest's
/// tail + any older pages the user scrolled in + live-streamed turns);
/// `older` indexes the not-yet-loaded rest by byte range; `aggregate` carries
/// the session-wide usage numbers the gauge reads (windowing must not skew
/// them); `indexedRef` is where slice reads resolve against.
package struct ConversationState: Sendable {
    package var turns: [SessionID: [Turn]]
    package var status: [SessionID: RunStatus]
    /// The not-yet-loaded older turns, oldest first — the infinite scroll's
    /// remaining pages. Empty/absent = the whole conversation is loaded.
    package var older: [SessionID: [TurnSlice]]
    /// The session-wide usage aggregate (whole-file, digest-computed, live
    /// stream increments absorbed) — the composer gauge's source now that
    /// `turns` no longer holds the whole conversation.
    package var aggregate: [SessionID: ConversationAggregate]
    /// Which file (and stamp) the session's `older` index and `payloadRef`s
    /// are valid against — the resolution for `readSlices`.
    package var indexedRef: [SessionID: IndexedHistoryRef]
    /// Sessions with an older-page load in flight — the sentinel row's
    /// spinner state and the double-fire guard.
    package var isLoadingOlder: Set<SessionID>

    package init(
        turns: [SessionID: [Turn]] = [:],
        status: [SessionID: RunStatus] = [:],
        older: [SessionID: [TurnSlice]] = [:],
        aggregate: [SessionID: ConversationAggregate] = [:],
        indexedRef: [SessionID: IndexedHistoryRef] = [:],
        isLoadingOlder: Set<SessionID> = []
    ) {
        self.turns = turns
        self.status = status
        self.older = older
        self.aggregate = aggregate
        self.indexedRef = indexedRef
        self.isLoadingOlder = isLoadingOlder
    }

    /// Attaches a tool_result onto the session's already-published turns
    /// (`Array<Turn>.applyToolResult` semantics). Still a targeted write on
    /// one `SessionID` key — parallel loops cannot clobber each other.
    package mutating func applyToolResult(_ update: ToolResultUpdate, for sessionID: SessionID) {
        turns[sessionID]?.applyToolResult(update)
    }

    /// One tool_results event's batch — each attached onto its invoking turn
    /// (matched by tool_use_id) in one mutation.
    package mutating func applyToolResults(_ updates: [ToolResultUpdate], for sessionID: SessionID) {
        for update in updates {
            applyToolResult(update, for: sessionID)
        }
    }

    /// The live stream loop's per-event publish: append one streamed
    /// assistant turn AND advance the digest-computed usage aggregate in one
    /// mutation — the gauge reads the aggregate now that `turns` is windowed.
    /// An absent aggregate (never digested — a brand-new session) is fine:
    /// the view model falls back to walking the un-windowed live turns.
    package mutating func appendStreamedTurn(_ turn: Turn, for sessionID: SessionID) {
        turns[sessionID, default: []].append(turn)
        aggregate[sessionID]?.absorb(turn)
    }

    /// Fills a lazily-decoded tool payload into the turn that invoked it
    /// (matched by `toolUseID`, newest first — the `applyToolResult`
    /// convention). The filled `body`/`result` stay in the buffer afterwards:
    /// the buffer doubles as the payload cache, so re-expanding the accordion
    /// never re-reads the file.
    package mutating func applyToolDetail(_ update: ToolDetailUpdate, for sessionID: SessionID) {
        guard var sessionTurns = turns[sessionID] else { return }
        for turnIndex in sessionTurns.indices.reversed() {
            guard let useIndex = sessionTurns[turnIndex].toolUses.firstIndex(
                where: { $0.toolUseID == update.toolUseID }
            ) else { continue }
            if let body = update.body {
                sessionTurns[turnIndex].toolUses[useIndex].body = body
            }
            if let result = update.result {
                sessionTurns[turnIndex].toolUses[useIndex].result = result
            }
            turns[sessionID] = sessionTurns
            return
        }
    }

    /// Begin a run for one session: seed its turns (the user's own
    /// instruction — start/rewind's optimistic `Turn`, plus any inherited
    /// prefix for a fork) and flip the session `.streaming` in ONE mutation —
    /// the own-instruction visibility fix. The live stream loop's effect only
    /// ever appends *assistant* turns, so without the optimistic turn the
    /// sender's own prompt would stay invisible until the first assistant
    /// token arrives (inconsistent with jsonl re-hydration, which always
    /// shows the user turn). Invariant this establishes: hydration
    /// (`Circuit.Sessions.loadConversation`) never *appends* — it only ever
    /// replaces the whole turns array, and only when strictly richer
    /// (`Compute.Sessions.hydrationVerdict`) — so the optimistic turn can never be
    /// duplicated, only (harmlessly) superseded once the on-disk jsonl
    /// catches up. Setting `.streaming` in the same mutation closes the race
    /// with hydration's "never clobber `.streaming`" guard atomically.
    package mutating func beginStreaming(seeding turns: [Turn], for sessionID: SessionID) {
        self.turns[sessionID] = turns
        status[sessionID] = .streaming
    }

    /// `beginStreaming(seeding:for:)`'s append variant — a resume keeps the
    /// already-buffered conversation and appends only the follow-up
    /// instruction. Same atomic append+`.streaming` invariant.
    package mutating func beginStreaming(appending turn: Turn, for sessionID: SessionID) {
        turns[sessionID, default: []].append(turn)
        status[sessionID] = .streaming
    }

    /// One older page's landing, in ONE mutation: prepend the re-materialized
    /// turns to the window, shrink `older` by the slices the page consumed
    /// (capped — a concurrent re-digest may have replaced the index), and
    /// clear the in-flight flag.
    package mutating func applyOlderPage(_ parsed: OlderTurnsParsed) {
        turns[parsed.sessionID] = parsed.turns + (turns[parsed.sessionID] ?? [])
        if var olderSlices = older[parsed.sessionID] {
            olderSlices.removeLast(Swift.min(parsed.consumedSlices, olderSlices.count))
            older[parsed.sessionID] = olderSlices
        }
        isLoadingOlder.remove(parsed.sessionID)
    }

    /// One digest's landing — window/older/aggregate/indexedRef in ONE
    /// mutation, with `.streaming` re-checked atomically inside: the live
    /// loop may have claimed the key between the pipeline's verdict and this
    /// write, and a stale digest must never clobber a running stream.
    /// `isLoadingOlder` is cleared too — a fresh index voids any in-flight
    /// page's claim.
    package mutating func applyDigest(_ digest: ConversationDigest, for id: SessionID) {
        guard status[id] != .streaming else { return }
        turns[id] = digest.window
        older[id] = digest.older
        aggregate[id] = digest.aggregate
        indexedRef[id] = IndexedHistoryRef(ref: digest.ref, stamp: digest.stamp)
        isLoadingOlder.remove(id)
    }

    /// Publish a run's completion status without ever downgrading a terminal
    /// one (`RunStatus.isTerminal`): once `.done`/`.failed`/`.stopped` is
    /// written, a later writer must not replace it. The race this closes: the
    /// stop saga writes `.stopped` *before* SIGTERMing the child (ordering is
    /// the primary defense — the EOF can only follow the SIGTERM), then the
    /// loop's ending verdict reads that EOF as `.failed("exited …")` and
    /// tries to publish it; this guard is the backstop that keeps `.stopped`.
    /// Every completion writer (the loop's final effect, the stop saga,
    /// `publishAgentRunFailure`) goes through here — only `beginStreaming`
    /// writes `status` directly, because starting a new run over a settled
    /// session is the one legitimate terminal→non-terminal transition.
    package mutating func settle(_ final: RunStatus, for sessionID: SessionID) {
        if let current = status[sessionID], current.isTerminal { return }
        status[sessionID] = final
    }

    /// Drops every per-session entry for one id — the delete pipeline's
    /// cleanup, kept here so a new keyed map cannot be forgotten at the one
    /// call site that removes sessions.
    package mutating func removeSession(_ id: SessionID) {
        turns.removeValue(forKey: id)
        status.removeValue(forKey: id)
        older.removeValue(forKey: id)
        aggregate.removeValue(forKey: id)
        indexedRef.removeValue(forKey: id)
        isLoadingOlder.remove(id)
    }
}
