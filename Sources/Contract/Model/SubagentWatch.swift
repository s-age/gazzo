import Foundation

// MARK: - Subagent watch vocabulary
//
// Siblings of `Watch.swift`'s single-file-watch vocabulary — NOT reuses: a
// subagent watch is staged (`<projectDir>` → `<sessionId>/` → `subagents/`,
// escalating as each level appears) and directory-scoped rather than a
// single file's kqueue, so it gets its own handle/cursor/signal/exit-reason
// types even though the shapes rhyme. The staging itself (which of the 3
// levels is currently watched) is never exposed here — it stays an
// `Infrastructure`-internal implementation detail (see
// `SubagentDirectoryWatcher`); Circuit only ever sees `.entriesChanged` /
// `.vanished` / `.stopped`, regardless of which level produced it.

/// The identifier of one staged subagent-directory watch — an id, not a
/// resource: the real `DispatchSourceFileSystemObject` (one per currently-
/// watched stage) stays inside `SubagentDirectoryWatcher` (Infrastructure);
/// only this crosses the bus. Minted once per `watchSubagents` arm and held
/// unchanged for the watch's whole lifetime — the 3-stage escalation never
/// surfaces as separate handles (a deliberate "escalation owner" design
/// decision).
package struct SubagentWatchHandle: Sendable, Hashable {
    package let id: UUID

    package init(id: UUID = UUID()) {
        self.id = id
    }
}

/// The subagent watch loop's payload — `WatchCursor`'s role, applied to a
/// subagent watch: the parent `SessionID` (both `SubagentsState.bySession`'s
/// key and what a re-list resolves against) plus the watch handle.
package struct SubagentWatchCursor: Sendable, Equatable {
    package let id: SessionID
    package let handle: SubagentWatchHandle

    package init(id: SessionID, handle: SubagentWatchHandle) {
        self.id = id
        self.handle = handle
    }
}

/// One low-level signal, as `Infrastructure.Subagent.nextSubagentChange`
/// reports it — internal to the watch loop; never crosses further than
/// `subagentWatchLoopPipe`'s own Switch.
package enum SubagentWatchSignal: Sendable, Equatable {
    /// Something changed at whichever stage is currently watched — a
    /// content write within `subagents/`, OR one level appearing (the
    /// escalation case: `<sessionId>/` or `subagents/` just showed up).
    /// Fired uniformly regardless of which level produced it: the loop
    /// always reacts by re-listing (`Infrastructure.Subagent.listSubagents`
    /// itself re-resolves the directory fresh, so an escalation-only event
    /// that finds nothing new yet is a harmless no-op pass).
    case entriesChanged
    /// The CURRENTLY watched level's own directory was deleted or renamed
    /// out from under the watch — terminal (see `SubagentWatchExitReason`).
    case vanished
    /// The watch has already ended (unwatched, or the handle was never
    /// known) — returned immediately rather than parking the caller on a
    /// continuation that would never resume.
    case stopped
}

/// Why a subagent watch loop ended — published into `SubagentsState.lastExit`
/// (scaled-down sibling of `WatchHandlesState.lastExit`: subagent watches
/// have no ABA-guarded handle to release, so one map is enough, no separate
/// buffer state). `SessionsViewModel`'s reconciler gates re-arming on it —
/// only `nil` (never failed, or a closed-then-reopened tab that cleared it)
/// permits arming; there is no `.stopped`/allow-through case yet (no explicit
/// unwatch command exists for subagent watches yet), so any
/// recorded reason blocks re-arming until the tab closes and reopens.
package enum SubagentWatchExitReason: Sendable, Equatable {
    /// The watched directory tree's current level vanished — terminal, no
    /// re-arm at any stage (mirrors `WatchExitReason.vanished`'s "no
    /// step-down" rule: closing the tab and reopening is what starts fresh).
    /// Written by `subagentCleanupWatchPipe`, before it releases the watcher.
    case vanished
    /// Any other abnormal end — most commonly `Infrastructure.Subagent.watchSubagents`
    /// throwing `SessionNotFoundError` because a brand-new session's tab
    /// opened optimistically before Claude Code created its native jsonl
    /// (the same window `Circuit.Sessions.watchSession`'s own preflight
    /// handles via `watchSessionPreflightSwitch`). Written by the executor's
    /// `catch` (`watchManagedSubagents`) — mirrors `WatchExitReason.failed`'s
    /// role as "the fallback Presentation uses when the call returns having
    /// never written an exit reason at all" (`subagentWatchDidFinish`
    /// defaults a never-written `lastExit` entry to `.failed` too).
    case failed
}
