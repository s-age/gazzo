import SwiftUI

/// The settings display tab (added alongside models/tools/prompt): the same
/// two `UserDefaults` keys (`ThoughtDisplay.hideDefaultsKey` /
/// `ToolUseDisplay.hideDefaultsKey`) as the Sessions menu, reachable from
/// the settings window.
///
/// Deliberately takes no `SettingsViewModel`: these are `@AppStorage`-backed
/// UI-only concerns (see `ThoughtDisplay`/`ToolUseDisplay`), never
/// `GazzoSettings` — there is no `model.settings` seam to route through, so
/// the toggles bind straight to `UserDefaults` like `ConversationView`'s do.
package struct DisplaySettingsView: View {
    package init() {}

    /// The global Hide Thoughts setting (see `ThoughtDisplay`) — same key
    /// the Sessions menu and `TurnRow` read.
    @AppStorage(ThoughtDisplay.hideDefaultsKey) private var hideThoughts = true

    /// The global Hide Tool Use setting (see `ToolUseDisplay`) — same key
    /// the Sessions menu and `TurnRow` read.
    @AppStorage(ToolUseDisplay.hideDefaultsKey) private var hideToolUses = true

    package var body: some View {
        Form {
            Section("Conversation") {
                Toggle("Hide Thoughts", isOn: $hideThoughts)
                Text("Show/hide thinking blocks (applies to every session).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Hide Tool Use", isOn: $hideToolUses)
                Text("Show/hide tool-use rows (applies to every session).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
