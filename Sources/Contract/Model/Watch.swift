import Foundation

// MARK: - Watch vocabulary
//
// The shared vocabulary behind per-open-tab jsonl watching: a kqueue-backed
// watch on ONE session's native file, scoped to exactly
// `SessionsViewModel.openTabs` — never the whole Spy catalog, never an
// unopened session. `WatchHandle` is an id, not a resource — the real
// `DispatchSourceFileSystemObject` stays inside `SessionFileWatcher`
// (Infrastructure); only the id crosses the bus, the same "only ids cross
// the bus" discipline `StreamHandle` already established for the agent
// stream loop.

/// The identifier of one file watch — an id, not a resource: the real
/// `DispatchSourceFileSystemObject` stays inside `SessionFileWatcher`
/// (Infrastructure); only this crosses the bus.
package struct WatchHandle: Sendable, Hashable {
    package let id: UUID

    package init(id: UUID = UUID()) {
        self.id = id
    }
}

/// The watch loop's payload — plays `StreamCursor`'s role for
/// `watchLoopPipe`: it carries both the session id (`ConversationState`'s
/// buffer key, and what the reload stages key their buffer reads/writes on)
/// and the watch handle. Both are needed at cleanup time: releasing the
/// entry (`WatchHandlesState.end(_:ifCurrent:)`) is an ABA-guarded compare,
/// so the exact handle the loop is currently holding must ride along rather
/// than being re-read from the buffer.
package struct WatchCursor: Sendable, Equatable {
    package let id: SessionID
    package let handle: WatchHandle

    package init(id: SessionID, handle: WatchHandle) {
        self.id = id
        self.handle = handle
    }
}

/// One low-level kqueue signal, as `Infrastructure.History.nextChange`
/// reports it — internal to the watch loop; never crosses further than
/// `watchLoopPipe`'s own Switch.
package enum SessionFileChangeSignal: Sendable, Equatable {
    /// The file was written/extended. No `IndexStamp` rides along — the
    /// reload stages re-`resolveRef`/re-stat via `hydrationVerdict` on every
    /// pass regardless, so carrying one here would be dead weight.
    case changed
    /// The file was deleted or renamed out from under the watch.
    case vanished
    /// The watch has already ended — unwatched, or the handle was never
    /// known — so `nextChange` returns this immediately rather than parking
    /// the caller on a continuation that would never resume.
    case stopped
}

/// Why a watch loop ended — the ONE fact `SessionsViewModel`'s reconciler
/// reads (via `WatchHandlesState.lastExit`) to decide whether it may re-arm
/// a watch for the same session. Only `.stopped` (or no exit recorded yet)
/// permits re-arming; `.vanished`/`.failed` are terminal until the tab
/// closes and reopens (Presentation clears `lastWatchExitReason` on close).
package enum WatchExitReason: Sendable, Equatable {
    /// `unwatchSession` ended the loop normally (tab close, ABA-safe
    /// handle-matched stop) — the ONE reason that permits re-arming.
    case stopped
    /// The watched file vanished — written by `watchSessionPipe`'s preflight
    /// or `cleanupWatchPipe` (both in Circuit). Never re-armed automatically.
    case vanished
    /// Any other abnormal end (an unexpected throw). Also the fallback
    /// Presentation uses when `watchSession`'s completion wait settles having
    /// never written an exit reason at all — Circuit's Void-return
    /// convention means the reason lives in the buffer, not the call's
    /// return value, and a value that was never written reads as `nil`,
    /// which `watchDidFinish` treats as `.failed`. Never re-armed
    /// automatically.
    case failed
}
