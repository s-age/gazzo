import Foundation

/// Feature-unit Store for the inline `ask_choice` question cards.
///
/// Source of truth for the pending `ask_choice` requests found in the
/// on-disk queue (`~/.gazzo/choices/requests`), written by the
/// `Circuit.Choices` pipelines (the FS watcher's `ingest` replaces it; a
/// picked option's `respond` removes its entry). Presentation only *reads*
/// this — each session tab's card shows its oldest request and queues the
/// rest. App must `allocate` it.
///
/// Deliberately a sibling of `PermissionsState`, not a generalization of it:
/// the two queues carry different request shapes and different verdict
/// semantics (a permission is fail-closed allow/deny; a choice has no deny,
/// only a selection or the server's timeout), and `PermissionsState` also
/// carries the permission-specific `promptToolUnavailableHint`.
package struct ChoicesState: Sendable {
    /// The pending requests, oldest first (`requestedAt` ascending — the
    /// order the children asked in is the order the user answers in).
    package var pending: [ChoiceRequest]

    package init(pending: [ChoiceRequest] = []) {
        self.pending = pending
    }
}
