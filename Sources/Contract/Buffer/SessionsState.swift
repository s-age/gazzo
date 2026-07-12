import Foundation

/// Feature-unit Store for the managed-session list.
///
/// Source of truth for the gazzo-managed sessions (`~/.gazzo/sessions`) and
/// their loading flag, written by the session pipelines. Presentation only
/// *reads* this; App must `allocate` it.
package struct SessionsState: Sendable {
    package var sessions: [SessionMeta]
    package var isLoading: Bool

    package init(sessions: [SessionMeta] = [], isLoading: Bool = false) {
        self.sessions = sessions
        self.isLoading = isLoading
    }

    /// Replace-or-insert one managed record and restore the catalog's
    /// activity ordering (`SessionMeta.byRecentActivity`) — the targeted
    /// write the agent sagas publish with (remove-by-id + append, so
    /// concurrent sagas can't lose each other's rows).
    package mutating func upsert(_ meta: SessionMeta) {
        sessions.removeAll { $0.id == meta.id }
        sessions.append(meta)
        sessions.sort(by: SessionMeta.byRecentActivity)
    }

    /// Drop one managed record by id — the delete pipeline's targeted write,
    /// symmetric with `ConversationState.removeSession`.
    package mutating func remove(_ id: SessionID) {
        sessions.removeAll { $0.id == id }
    }

    /// The stream loop's init-reconcile publish: drop both the minted and the
    /// reported ids, then insert the reconciled record — still a targeted
    /// remove-by-id + append, so concurrent loops can't lose each other's
    /// rows.
    package mutating func reconcile(replacingMinted mintedID: SessionID, with meta: SessionMeta) {
        sessions.removeAll { $0.id == mintedID || $0.id == meta.id }
        sessions.append(meta)
    }
}
