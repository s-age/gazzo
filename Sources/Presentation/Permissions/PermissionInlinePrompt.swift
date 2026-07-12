import SwiftUI
import Contract

/// The inline `ask_permission` confirmation card, pinned between a session
/// tab's transcript and its composer — the sheet's replacement for
/// session-attributed requests (RootView's sheet remains only as the
/// fallback for *unattributed* requests, which have no session tab to inline
/// into). Pinned below the transcript rather than inserted into its scroll
/// content so the verdict is always visible — a card scrolled out of view
/// would hide that a headless `claude` child is blocked waiting on it.
///
/// Shows the tool name, the pretty-printed input JSON (collapsible, expanded
/// by default — what would be approved must be visible before approving),
/// and the Deny/Allow verdict as a `ChoicePromptView` (mouse click, or
/// ←/→/↑/↓ + Enter). **Fail-closed:** the initial focus is Deny, so a blind
/// Enter denies — it can never silently approve; and there is no dismissal —
/// the card stays until an explicit verdict, because the asking child is
/// blocked on it (the same reason `PermissionRequestSheet` disables
/// interactive dismissal).
///
/// **Identity:** callers apply `.id(request.id)` so answering — which swaps
/// `current(in:)` to the next queued request — resets the collapse state and
/// the verdict focus for the new request.
package struct PermissionInlinePrompt: View {
    private let model: PermissionsViewModel
    private let request: PermissionRequest
    /// How many more requests wait behind this one *in the same session* —
    /// rendered as the "N more" caption (tabs already split the queue per
    /// session, so cross-session counts belong to their own tabs' badges).
    private let queuedCount: Int
    /// The input-JSON disclosure — expanded by default (informed consent);
    /// collapsible to give a long transcript its space back. View-local and
    /// per-request (reset via the caller's `.id(request.id)`).
    @State private var isInputExpanded = true

    package init(model: PermissionsViewModel, request: PermissionRequest, queuedCount: Int) {
        self.model = model
        self.request = request
        self.queuedCount = queuedCount
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Permission Request", systemImage: "lock.shield")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text(request.toolName)
                    .font(.callout.monospaced())
                Spacer()
                if queuedCount > 0 {
                    Text("\(queuedCount) more request(s) waiting")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            DisclosureGroup(isExpanded: $isInputExpanded.withoutAnimation()) {
                ScrollView {
                    Text(model.prettyInput(for: request))
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 160)
                .cardBackground(cornerRadius: Radius.chip)
            } label: {
                Text("Input")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                // Deny first (initial focus — the fail-closed default), Allow
                // to its right: → reaches toward approval, ← retreats to
                // denial, matching `PermissionRequestSheet`'s button order.
                ChoicePromptView(
                    options: [
                        ChoiceOption(id: "deny", label: "Deny"),
                        ChoiceOption(id: "allow", label: "Allow"),
                    ],
                    initialFocusIndex: 0
                ) { option in
                    model.respond(request, approved: option.id == "allow")
                }
            }
        }
        .padding(12)
        .cardBackground(.orange)
    }
}
