import Foundation
import Observation
import Kernel
import Contract

/// View model for the permission prompts: the pending `ask_permission`
/// requests read observably from `PermissionsState` (written by the
/// `Circuit.Permissions` pipelines off the FS-watched queue), plus the drive
/// side of the Allow/Deny verdict (`dispatch` — a short command).
///
/// Two presentation surfaces share this VM: the **inline card** in each
/// session tab (`PermissionInlinePrompt` — `current(in:)`/`queuedCount(in:)`
/// slice the queue per session) and the **fallback sheet** for unattributed
/// requests (`unattributedCurrent` — a child spawned outside gazzo's session
/// flow has no tab to inline into).
@Observable
@MainActor
package final class PermissionsViewModel {
    private let kernel: Kernel

    /// Request ids already answered this VM lifetime — the arch-presentation
    /// idempotency pattern: `respond` is fire-and-forget, so a double-tap (or
    /// a re-render between the dispatch and the buffer settling) must be
    /// deduped locally. Pruned against the live pending set on every answer
    /// (the settle path: once the pipeline removed the entry, the marker has
    /// done its job).
    private var answeredIDs: Set<String> = []

    package init(kernel: Kernel) {
        self.kernel = kernel
    }

    /// The pending queue, oldest first (buffer read — registers observation).
    var pending: [PermissionRequest] { kernel.buffer.read(PermissionsState.self).pending }

    /// What a session tab's inline card shows: the session's oldest request
    /// not yet answered from here. Once answered, a request stops being
    /// current immediately (before the buffer settles), so the card advances
    /// to the next queued request without flicker.
    func current(in sessionID: SessionID) -> PermissionRequest? {
        pending.first { $0.sessionID == sessionID && !answeredIDs.contains($0.id) }
    }

    /// How many more of this session's requests wait behind its current one
    /// (the inline card's "N more" caption — per session, because tabs
    /// already split the queue; other sessions' requests show on their own
    /// tabs' badges).
    func queuedCount(in sessionID: SessionID) -> Int {
        max(pending.count(where: { $0.sessionID == sessionID && !answeredIDs.contains($0.id) }) - 1, 0)
    }

    /// What the fallback sheet shows: the oldest unanswered request with **no
    /// session attribution** (`sessionID == nil` — a child spawned outside
    /// gazzo's session flow, e.g. the user's own `claude` with GazzoMCP
    /// configured ambiently). Session-attributed requests never surface here
    /// — their tab's inline card owns them (a freshly started session's tab
    /// exists before its `SessionMeta` record lands, so keying the split on
    /// attribution rather than on "is managed" avoids double-presenting
    /// during that window).
    var unattributedCurrent: PermissionRequest? {
        pending.first { $0.sessionID == nil && !answeredIDs.contains($0.id) }
    }

    /// How many more unattributed requests wait behind `unattributedCurrent`.
    var unattributedQueuedCount: Int {
        max(pending.count(where: { $0.sessionID == nil && !answeredIDs.contains($0.id) }) - 1, 0)
    }

    /// Answer the request: persist the verdict (which unblocks the asking
    /// `claude` child) and let the pipeline drop it from the queue.
    func respond(_ request: PermissionRequest, approved: Bool) {
        guard answeredIDs.insert(request.id).inserted else { return }
        // Settle path: drop markers for ids the buffer no longer holds.
        let live = Set(pending.map(\.id))
        answeredIDs.formIntersection(live)
        kernel.dispatch(
            Callable.Circuit.Permissions.respond,
            RespondPermissionPayload(id: request.id, approved: approved)
        )
    }

    /// The session attribution line: the managed session's display name when
    /// the request's `sessionID` matches one (name, else the id — the same
    /// fallback the Sessions pane uses), else `nil` (an unattributed child).
    func sessionLabel(for request: PermissionRequest) -> String? {
        guard let sessionID = request.sessionID else { return nil }
        let sessions = kernel.buffer.read(SessionsState.self).sessions
        guard let meta = sessions.first(where: { $0.id == sessionID }) else { return sessionID }
        if let name = meta.name, !name.isEmpty { return name }
        return meta.id
    }

    /// The request's input JSON, pretty-printed for the dialog (falls back to
    /// the raw text when it isn't parseable JSON — never hides what would be
    /// approved).
    func prettyInput(for request: PermissionRequest) -> String {
        guard
            let object = try? JSONSerialization.jsonObject(with: Data(request.inputJSON.utf8)),
            let data = try? JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted, .sortedKeys]
            ),
            let text = String(data: data, encoding: .utf8)
        else { return request.inputJSON }
        return text
    }
}
