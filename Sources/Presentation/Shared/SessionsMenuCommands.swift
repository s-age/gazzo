import SwiftUI

/// The **Sessions** menu — a custom top-level menu (`CommandMenu`, same
/// mechanism as the DEBUG-only Debug menu) holding the "Hide Thoughts"/
/// "Hide Tool Use" toggles. Originally these lived in the standard View menu
/// via `CommandGroup(after: .toolbar)`; a dedicated Sessions menu was chosen
/// instead so session-display concerns have their own home (and future
/// session commands a place to land). Presentation-side per the app-side
/// rule ("Commands are Presentation-side — App only mounts it") — `GazzoApp`
/// adds `SessionsMenuCommands()` to its `.commands` builder.
///
/// Same two `@AppStorage` keys as `DisplaySettingsView` and `TurnRow` — one
/// more control on the same one-key-many-consumers arrangement, no new state.
/// (The former third control, `ConversationView`'s header toggle row, was
/// removed to reclaim vertical space in split panes.)
package struct SessionsMenuCommands: Commands {
    package init() {}

    @AppStorage(ThoughtDisplay.hideDefaultsKey) private var hideThoughts = true
    @AppStorage(ToolUseDisplay.hideDefaultsKey) private var hideToolUses = true

    package var body: some Commands {
        CommandMenu("Sessions") {
            Toggle("Hide Thoughts", isOn: $hideThoughts)
            Toggle("Hide Tool Use", isOn: $hideToolUses)
        }
    }
}
