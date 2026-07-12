import SwiftUI
import Contract

/// The inline `ask_choice` question card, pinned between a session tab's
/// transcript and its composer — the same fixed slot the permission card
/// uses (a blocked child's question must never scroll out of view), rendered
/// **only while no permission card is showing for the session** (the caller
/// enforces that priority: a pending permission is blocking Claude Code's
/// whole tool pipeline, so it goes first; the choice card surfaces the
/// moment the permission queue drains).
///
/// Shows the question text and the N options as a `ChoicePromptView` (mouse
/// click, or ←/→/↑/↓ + Enter — clamped movement, no wrap; the component's
/// existing behavior). **Initial focus is the first option:** unlike a
/// permission verdict there is no "dangerous side" to fail closed toward —
/// the options are peers, so the model's first-listed choice is the natural
/// starting point. There is no dismissal — the card stays until an explicit
/// pick, because the asking child is blocked on it (its only other exit is
/// the server's own timeout, which withdraws the request and drops the card).
///
/// **Identity:** callers apply `.id(request.id)` so answering — which swaps
/// `current(in:)` to the next queued request — resets the option focus for
/// the new question.
package struct ChoiceInlinePrompt: View {
    private let model: ChoicesViewModel
    private let request: ChoiceRequest
    /// How many more requests wait behind this one *in the same session* —
    /// rendered as the "N more" caption (tabs already split the queue per
    /// session).
    private let queuedCount: Int

    package init(model: ChoicesViewModel, request: ChoiceRequest, queuedCount: Int) {
        self.model = model
        self.request = request
        self.queuedCount = queuedCount
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Question from Agent", systemImage: "questionmark.bubble")
                    .font(.headline)
                    .foregroundStyle(.blue)
                Spacer()
                if queuedCount > 0 {
                    Text("\(queuedCount) more question(s) waiting")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(request.question)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Spacer()
                // Options in the model's order; ids are the indices (labels
                // may repeat — the index is the answer, never the string).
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
        .padding(12)
        .cardBackground(.blue)
    }
}
