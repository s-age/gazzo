import SwiftUI

/// The global "Hide Thoughts" setting — one `UserDefaults` key shared by the
/// controls (the Sessions menu + the settings display tab) and every consumer
/// (`TurnRow` hides its thought rows when set). Default **true**: the model's
/// thinking is noise until the user opts in. A UI-only concern — deliberately
/// NOT in the `~/.gazzo` settings store (same policy as `ToolUseDisplay`).
package enum ThoughtDisplay {
    package static let hideDefaultsKey = "hideThoughts"
}

/// One thinking block under an assistant turn — an accordion like
/// `ToolUseRow`: the chip is the disclosure label (first line as the
/// preview), the expansion shows the whole thought, secondary and italic so
/// it never competes with the reply text.
struct ThoughtRow: View {
    let text: String

    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded.withoutAnimation()) {
            Text(text)
                .font(.callout.italic())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 2)
                .padding(.top, 4)
        } label: {
            chip
        }
    }

    private var chip: some View {
        HStack(spacing: 4) {
            Image(systemName: "brain")
            Text("Thinking").bold()
            if let preview = text.split(separator: "\n", omittingEmptySubsequences: true).first {
                Text(preview).lineLimit(1)
            }
        }
        .font(.caption.italic())
        .foregroundStyle(.secondary)
    }
}
