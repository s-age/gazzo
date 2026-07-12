import SwiftUI
import Contract

/// The **fallback** choice-question dialog, for *unattributed* requests only
/// (`sessionID == nil` — a child spawned outside gazzo's session flow, e.g.
/// the user's own `claude` with GazzoMCP configured ambiently): one pending
/// request at a time — the question plus the option row. Presented from
/// `RootView` whenever `ChoicesViewModel.unattributedCurrent` exists (and no
/// unattributed *permission* request is showing — permissions keep priority
/// on the single window-level sheet slot); answering advances to the next
/// queued unattributed request until they drain and the sheet dismisses
/// itself. Same receptacle policy as `PermissionRequestSheet` — letting
/// unattributed questions silently time out would look like a hang to the
/// asking agent's user.
///
/// Session-attributed requests never reach this sheet — their session tab's
/// `ChoiceInlinePrompt` owns them.
///
/// Interactive dismissal is disabled: a headless `claude` child is blocked on
/// this selection — Esc silently making it dangle (until the server's
/// timeout errors it out) would look like a hang. Picking an option is the
/// only exit.
package struct ChoiceRequestSheet: View {
    private let model: ChoicesViewModel
    private let request: ChoiceRequest

    package init(model: ChoicesViewModel, request: ChoiceRequest) {
        self.model = model
        self.request = request
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Question from Agent", systemImage: "questionmark.bubble")
                .font(.headline)

            Text(request.question)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                if model.unattributedQueuedCount > 0 {
                    Text("\(model.unattributedQueuedCount) more question(s) waiting")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ChoicePromptView(
                    options: request.choices.enumerated().map { index, label in
                        ChoiceOption(id: String(index), label: label)
                    },
                    initialFocusIndex: 0
                ) { option in
                    guard let index = Int(option.id) else { return }
                    model.respond(request, index: index)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 440)
        .interactiveDismissDisabled()
    }
}
