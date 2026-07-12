import Foundation

/// Feature-unit Store for the per-open-tab file watch loops. Keyed by
/// session, mirroring `ActiveRunsState`'s "only ids cross the
/// bus" shape: `handles` is the live watch's id (the real
/// `DispatchSourceFileSystemObject` stays inside `SessionFileWatcher`);
/// `lastExit` is the ONE fact `SessionsViewModel`'s reconciler reads to
/// decide whether re-arming a watch is allowed.
///
/// Written by the `Circuit.Sessions` watch pipelines
/// (`watchSessionPipe`/`watchLoopPipe`/`cleanupWatchPipe`/`unwatchSessionPipe`);
/// Presentation only reads it. App must `allocate` it.
package struct WatchHandlesState: Sendable {
    package var handles: [SessionID: WatchHandle]
    package var lastExit: [SessionID: WatchExitReason]

    package init(
        handles: [SessionID: WatchHandle] = [:],
        lastExit: [SessionID: WatchExitReason] = [:]
    ) {
        self.handles = handles
        self.lastExit = lastExit
    }

    /// The watch's publish: this session's watch is now live under `handle`.
    package mutating func begin(_ handle: WatchHandle, for id: SessionID) {
        handles[id] = handle
    }

    /// End the watch for `id`, but ONLY if the caller's `handle` is still the
    /// current one — the ABA guard. `unwatchSessionPipe` reads its handle at
    /// tab-close time, and by the time its dispatched command actually runs a
    /// NEW watch may already have replaced it (a fast close-then-reopen).
    /// Ending the stale caller's own entry must never clobber the new watch.
    package mutating func end(_ id: SessionID, ifCurrent handle: WatchHandle) {
        guard handles[id] == handle else { return }
        handles[id] = nil
    }
}
