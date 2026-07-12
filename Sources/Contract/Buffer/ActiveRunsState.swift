import Foundation

/// Feature-unit Store for the live child processes: which sessions have a
/// spawned `claude` run right now, and the `StreamHandle` that operates it.
///
/// The handle is an **id, not a resource** (the `Process`/pipes stay inside
/// `ClaudeCLIAgent`), so holding it here satisfies "only ids cross the bus" —
/// and since `RunStatus.streaming` already lives in the buffer, the id needed
/// to act on that run is the same class of state: Circuit writes (the spawn
/// stage publishes, the stop saga and the executors' release read+clear),
/// Presentation observes (a Stop affordance needs only the session id).
///
/// Keyed by session — targeted `mutate`s on one `SessionID`, so N parallel
/// stream loops cannot clobber each other. App must `allocate` it.
package struct ActiveRunsState: Sendable {
    package var handles: [SessionID: StreamHandle]

    package init(handles: [SessionID: StreamHandle] = [:]) {
        self.handles = handles
    }

    /// The spawn stage's publish: this session's run is now operable.
    package mutating func begin(_ handle: StreamHandle, for sessionID: SessionID) {
        handles[sessionID] = handle
    }

    /// The release: the run ended (normally, by stop, or through the error
    /// boundary) and its handle must not linger — a stale entry would let a
    /// later Stop click target a reaped child (harmless only because
    /// `Infrastructure.Agent.stop` is idempotent, but still noise).
    package mutating func end(_ sessionID: SessionID) {
        handles.removeValue(forKey: sessionID)
    }
}
