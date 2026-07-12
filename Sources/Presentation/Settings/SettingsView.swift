import SwiftUI
import Contract

/// The settings window — the standard macOS `Settings` scene (⌘, and the
/// toolbar gear both open it; a normal window, never pinned frontmost) — a
/// multi-tab `TabView`.
///
/// The tabs:
/// - **models** — `ModelsSettingsView`: builtin visibility +
///   user-defined models, edited through `model.save(_:)`.
/// - **tools** — `ToolsSettingsView`: user-added completion
///   candidates + the new-session default allowed/disallowed selections,
///   edited through the same seam.
/// - **prompt** — `PromptSettingsView`: a new session's
///   default model/directory plus the Enter ⇄ Cmd+Enter swap,
///   edited through the same seam.
/// - **display** — `DisplaySettingsView`: the Hide Thoughts/Hide Tool Use
///   toggles, shared with the Sessions menu — `@AppStorage` directly, no
///   `SettingsViewModel` seam (see `DisplaySettingsView`).
/// - **imagegen** — `ImageGenSettingsView`: the
///   `generate_image` resolution ladder's default model
///   (`ImageGenSettings.defaultModel`) plus per-family generation-default
///   overrides + the idle-unload lease (`GazzoSettings.imageGen`), edited
///   through the same seam. `GazzoMCP` reads `~/.gazzo/settings.json` fresh
///   per call, so no GUI-side notification is needed.
package struct SettingsView: View {
    private let model: SettingsViewModel

    package init(model: SettingsViewModel) {
        self.model = model
    }

    package var body: some View {
        TabView {
            Tab("models", systemImage: "cpu") {
                ModelsSettingsView(model: model)
            }
            Tab("tools", systemImage: "wrench.and.screwdriver") {
                ToolsSettingsView(model: model)
            }
            Tab("prompt", systemImage: "keyboard") {
                PromptSettingsView(model: model)
            }
            Tab("display", systemImage: "eye") {
                DisplaySettingsView()
            }
            Tab("imagegen", systemImage: "wand.and.stars") {
                ImageGenSettingsView(model: model)
            }
        }
        // Sized for the models tab (the densest one: 9 builtin rows + the
        // user section + the add form, scrolling inside its grouped Form).
        .frame(width: 560, height: 480)
    }
}
