import Foundation
import Observation
import Kernel
import Contract

/// View model for the `ask_choice` question prompts: the pending requests
/// read observably from `ChoicesState` (written by the `Circuit.Choices`
/// pipelines off the FS-watched queue), plus the drive side of the option
/// pick (`dispatch` — a short command). The structural twin of
/// `PermissionsViewModel`, over the choices queue.
///
/// Two presentation surfaces share this VM: the **inline card** in each
/// session tab (`ChoiceInlinePrompt` — `current(in:)`/`queuedCount(in:)`
/// slice the queue per session) and the **fallback sheet** for unattributed
/// requests (`unattributedCurrent` — a child spawned outside gazzo's session
/// flow has no tab to inline into; same receptacle policy as permissions).
@Observable
@MainActor
package final class ChoicesViewModel {
    private let kernel: Kernel

    /// Request ids already answered this VM lifetime — the arch-presentation
    /// idempotency pattern: `respond` is fire-and-forget, so a double-pick
    /// (or a re-render between the dispatch and the buffer settling) must be
    /// deduped locally. Pruned against the live pending set on every answer
    /// (the settle path: once the pipeline removed the entry, the marker has
    /// done its job).
    private var answeredIDs: Set<String> = []

    package init(kernel: Kernel) {
        self.kernel = kernel
    }

    /// The pending queue, oldest first (buffer read — registers observation).
    var pending: [ChoiceRequest] { kernel.buffer.read(ChoicesState.self).pending }

    /// What a session tab's inline card shows: the session's oldest request
    /// not yet answered from here. Once answered, a request stops being
    /// current immediately (before the buffer settles), so the card advances
    /// to the next queued request without flicker.
    func current(in sessionID: SessionID) -> ChoiceRequest? {
        pending.first { $0.sessionID == sessionID && !answeredIDs.contains($0.id) }
    }

    /// How many more of this session's requests wait behind its current one
    /// (the inline card's "N more" caption — per session, because tabs
    /// already split the queue).
    func queuedCount(in sessionID: SessionID) -> Int {
        max(pending.count(where: { $0.sessionID == sessionID && !answeredIDs.contains($0.id) }) - 1, 0)
    }

    /// What the fallback sheet shows: the oldest unanswered request with **no
    /// session attribution** (`sessionID == nil` — a child spawned outside
    /// gazzo's session flow, e.g. the user's own `claude` with GazzoMCP
    /// configured ambiently). Session-attributed requests never surface here
    /// — their tab's inline card owns them (attribution, not "is managed",
    /// keys the split; same rationale as `PermissionsViewModel`).
    var unattributedCurrent: ChoiceRequest? {
        pending.first { $0.sessionID == nil && !answeredIDs.contains($0.id) }
    }

    /// How many more unattributed requests wait behind `unattributedCurrent`.
    var unattributedQueuedCount: Int {
        max(pending.count(where: { $0.sessionID == nil && !answeredIDs.contains($0.id) }) - 1, 0)
    }

    /// Answer the request with the picked option's index: persist the
    /// selection (which unblocks the asking `claude` child's `ask_choice`
    /// call) and let the pipeline drop it from the queue.
    func respond(_ request: ChoiceRequest, index: Int) {
        guard request.choices.indices.contains(index) else { return }
        guard answeredIDs.insert(request.id).inserted else { return }
        // Settle path: drop markers for ids the buffer no longer holds.
        let live = Set(pending.map(\.id))
        answeredIDs.formIntersection(live)
        kernel.dispatch(
            Callable.Circuit.Choices.respond,
            RespondChoicePayload(id: request.id, index: index)
        )
    }

    /// The session attribution line: the managed session's display name when
    /// the request's `sessionID` matches one (name, else the id — the same
    /// fallback the Sessions pane uses), else `nil` (an unattributed child).
    func sessionLabel(for request: ChoiceRequest) -> String? {
        guard let sessionID = request.sessionID else { return nil }
        let sessions = kernel.buffer.read(SessionsState.self).sessions
        guard let meta = sessions.first(where: { $0.id == sessionID }) else { return sessionID }
        if let name = meta.name, !name.isEmpty { return name }
        return meta.id
    }
}
