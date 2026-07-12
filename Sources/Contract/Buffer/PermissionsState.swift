import Foundation

/// Feature-unit Store for the permission-prompt dialog.
///
/// Source of truth for the pending `ask_permission` requests found in the
/// on-disk queue (`~/.gazzo/permissions/requests`), written by the
/// `Circuit.Permissions` pipelines (the FS watcher's `ingest` replaces it; a
/// dialog answer's `respond` removes its entry). Presentation only *reads*
/// this — the dialog shows `pending.first` and queues the rest. App must
/// `allocate` it.
package struct PermissionsState: Sendable {
    /// The pending requests, oldest first (`requestedAt` ascending — the
    /// order the children asked in is the order the user answers in).
    package var pending: [PermissionRequest]
    /// Why GUI permission prompts are unavailable this launch, or `nil` when
    /// the `GazzoMCP` server binary resolved. Seeded **once, at allocation**
    /// by App (the ring that resolves the binary) — no pipeline writes it.
    /// Non-nil makes the Sessions pane render a persistent warning above the
    /// composer: sessions still start, but `ask_permission` prompts cannot
    /// reach the GUI (the CLI auto-denies), and silently degrading was
    /// exactly the bug this field closes.
    package var promptToolUnavailableHint: String?

    package init(pending: [PermissionRequest] = [], promptToolUnavailableHint: String? = nil) {
        self.pending = pending
        self.promptToolUnavailableHint = promptToolUnavailableHint
    }
}
