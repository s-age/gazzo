import SwiftUI
import Contract

/// The **fallback** permission-prompt dialog, for *unattributed* requests
/// only (`sessionID == nil` — a child spawned outside gazzo's session flow,
/// e.g. the user's own `claude` with GazzoMCP configured ambiently): one
/// pending request at a time — tool name, the pretty-printed input JSON, and
/// the Allow/Deny verdict buttons. Presented from `RootView` whenever
/// `PermissionsViewModel.unattributedCurrent` exists; answering advances to
/// the next queued unattributed request (the sheet's `item` identity
/// changes) until they drain and the sheet dismisses itself.
///
/// Session-attributed requests never reach this sheet — their session tab's
/// `PermissionInlinePrompt` owns them (the inline-permission card).
///
/// Interactive dismissal is disabled: a headless `claude` child is blocked on
/// this verdict — Esc silently making it dangle (until the server's timeout
/// denies it) would look like a hang. Deny is the explicit way out.
package struct PermissionRequestSheet: View {
    private let model: PermissionsViewModel
    private let request: PermissionRequest

    package init(model: PermissionsViewModel, request: PermissionRequest) {
        self.model = model
        self.request = request
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Permission Request", systemImage: "lock.shield")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                if let session = model.sessionLabel(for: request) {
                    LabeledContent("Session") {
                        Text(session)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                LabeledContent("Tool") {
                    Text(request.toolName)
                        .font(.callout.monospaced())
                }
            }
            .font(.callout)

            ScrollView {
                Text(model.prettyInput(for: request))
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(minHeight: 120, maxHeight: 260)
            .cardBackground(cornerRadius: Radius.chip)

            HStack {
                if model.unattributedQueuedCount > 0 {
                    Text("\(model.unattributedQueuedCount) more request(s) waiting")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Deny", role: .cancel) {
                    model.respond(request, approved: false)
                }
                .keyboardShortcut(.cancelAction)
                Button("Allow") {
                    model.respond(request, approved: true)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 440)
        .interactiveDismissDisabled()
    }
}
